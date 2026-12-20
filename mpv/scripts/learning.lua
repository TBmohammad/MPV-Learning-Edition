local mp = require 'mp'
local options = require 'mp.options'
local utils = require 'mp.utils'
local input = require 'mp.input'
local msg = require 'mp.msg'

local opts = {repeats = 3, reveal_seconds = 5, secondary_font = 'Vazirmatn', secondary_color = 'FFFFFF'}
options.read_options(opts, 'learning')

local function get(name, fallback)
    local value = mp.get_property_native(name, fallback)
    if value == false and (name == 'sid' or name == 'secondary-sid') then return 'no' end
    return value
end
local function set(name, value) return mp.set_property_native(name, value) end
local function notice(message) mp.osd_message(message, 2) end
local function bind(name, callback) mp.add_key_binding(nil, name, callback) end

local clip_generation = 0
local mode = 'Cinema'
local primary_visible = true
local secondary_visible = false
local primary_x, secondary_x = 50, 50
local primary_exact, secondary_exact = false, false
local primary_edge, secondary_edge = false, false
local placement
local previous_window_dragging
local autopause = false
local segment
local last_pause
local last_dialogue
local track_signature
local track_generation = 0
local refresh_tracks
local reveal_timer
local reveal_primary_before
local preference_timer
local work_timer
local dialog_request
local sync_studio_proc
local sync_studio_timer
local sync_studio_file
local sync_studio_seq = 0
local in_app_sync
local dialogue_panel
local dialogue_panel_serial = 0
local transcripts = {}
local primary_overlay = mp.create_osd_overlay('ass-events')
local secondary_overlay = mp.create_osd_overlay('ass-events')
local position_overlay = mp.create_osd_overlay('ass-events')
primary_overlay.z, secondary_overlay.z, position_overlay.z = 5, 5, 10

local bitmap_codecs = {hdmv_pgs_subtitle = true, dvd_subtitle = true, dvb_subtitle = true, xsub = true}
local english = {en = true, eng = true, english = true}
local persian = {fa = true, fas = true, per = true, pes = true, farsi = true, persian = true}
local function language(track)
    local lang = (track.lang or ''):lower():match('^([a-z]+)')
    if english[lang] then return 'en' end
    if persian[lang] then return 'fa' end
    local text = (track.title or '') .. ' ' .. (track['external-filename'] or ''):match('[^/]*$')
    for token in text:lower():gmatch('[a-z]+') do
        if persian[token] then return 'fa' end
        if english[token] then return 'en' end
    end
    if text:find('فارسی', 1, true) then return 'fa' end
end

local function subtitles()
    local tracks = {}
    for _, track in ipairs(get('track-list', {})) do
        if track.type == 'sub' then tracks[#tracks + 1] = track end
    end
    return tracks
end

local function selected(property)
    local id = get(property)
    for _, track in ipairs(subtitles()) do
        if track.id == id then return track end
    end
end

local function bool_label(value) return value and 'On' or 'Off' end
local function time_label(seconds)
    seconds = math.max(0, tonumber(seconds) or 0)
    return string.format('%02d:%02d:%02d', math.floor(seconds / 3600),
        math.floor(seconds / 60) % 60, math.floor(seconds) % 60)
end

local function subprocess(args, payload, callback)
    return mp.command_native_async({
        name = 'subprocess', args = args, stdin_data = payload,
        capture_stdout = true, capture_stderr = true, capture_size = 16 * 1024 * 1024,
        playback_only = false,
    }, function(ok, result, error_message)
        callback(ok and result and result.status == 0, result or {}, error_message)
    end)
end

local function helper_args(action)
    local path = mp.command_native({'expand-path', '~~/tools/learning.py'})
    return {'python3', '-B', path, action}
end

local function helper(action, record, callback)
    return subprocess(helper_args(action), record and utils.format_json(record), callback)
end

local function data_path(name)
    local home = os.getenv('XDG_DATA_HOME') or (os.getenv('HOME') and (os.getenv('HOME') .. '/.local/share'))
    local directory = os.getenv('MPV_LEARNING_DATA') or (home and (home .. '/mpv-learning'))
    return directory and (directory .. '/' .. name)
end

local function read_data(name)
    local path = data_path(name)
    local file = path and io.open(path, 'r')
    if not file then return end
    local data = utils.parse_json(file:read('*a'))
    file:close()
    return type(data) == 'table' and data or nil
end

local function action(name, arg)
    local command = {'script-message-to', mp.get_script_name(), 'do-' .. name}
    if arg ~= nil then command[#command+1] = tostring(arg) end
    return command
end

local function item(title, name, arg, hint)
    return {title = title, value = action(name, arg), hint = hint}
end

local function menu(kind, title, entries, search)
    mp.commandv('script-message-to', 'uosc', 'open-menu', utils.format_json({
        type = 'learning-' .. kind, title = title, items = entries,
        search_style = search and 'palette' or nil,
    }))
end

local function status()
    local has_ab = type(get('ab-loop-a')) == 'number' and type(get('ab-loop-b')) == 'number'
    local active = mode ~= 'Cinema' or autopause or segment ~= nil or has_ab or reveal_timer ~= nil
    local labels = {mode}
    if autopause then labels[#labels + 1] = 'Auto-pause' end
    if segment then labels[#labels + 1] = segment.bilingual and 'Persian dialogue replay' or (segment.remaining and 'Repeat' or 'Loop')
    elseif has_ab then labels[#labels + 1] = 'A–B loop' end
    if reveal_timer then labels[#labels + 1] = 'Subtitle reveal' end
    set('user-data/mpv-learning', {
        mode = mode, auto_pause = autopause, dialogue_loop = segment ~= nil,
        secondary_visible = secondary_visible, temporary_reveal = reveal_timer ~= nil,
        bilingual_replay = segment ~= nil and segment.bilingual == true,
    })
    mp.commandv('script-message-to', 'uosc', 'set-button', 'learning', utils.format_json({
        icon = 'school', active = active, tooltip = table.concat(labels, ' · '),
        badge = autopause and 'P' or (segment and '↻' or nil), command = action('menu'),
    }))
end

local function text_color(value)
    local rgb = type(value) == 'string' and value:match('(%x%x%x%x%x%x)$') or 'FFFFFF'
    return rgb:sub(5, 6) .. rgb:sub(3, 4) .. rgb:sub(1, 2)
end

local function draw_subtitle(overlay, dims, text, x, y, align, font, scale, color)
    if not text or text == '' or not dims or dims.w < 1 or dims.h < 1 then
        overlay:remove()
        return
    end
    font = font:gsub('[{}\\]', '')
    local resolution = dims.h / 720
    local size = get('sub-font-size', 39) * scale * resolution
    overlay.res_x = dims.w
    overlay.res_y = dims.h
    overlay.data = string.format(
        '{\\an%d\\pos(%.1f,%.1f)\\fn%s\\fs%.1f\\bord%.1f\\shad%.1f\\1c&H%s&\\3c&H141110&\\4c&H000000&}%s',
        align, x, y, font, math.max(1, size), get('sub-border-size', 2.4) * resolution,
        get('sub-shadow-offset', 1.1) * resolution, text_color(color), mp.command_native({'escape-ass', text}))
    overlay:update()
end

local function placed_subtitle(overlay, dims, text, x, y, font, scale, color, vertical_anchor)
    local align = (x < 25 and 4 or (x > 75 and 6 or 5)) + (vertical_anchor or 0)
    draw_subtitle(overlay, dims, text, dims.w * x / 100, dims.h * y / 100, align, font, scale, color)
end

local function update_primary()
    if not primary_exact then primary_overlay:remove(); return end
    local track = selected('sid')
    local custom = track and not bitmap_codecs[track.codec]
    local native = primary_visible and not custom
    if get('sub-visibility') ~= native then set('sub-visibility', native) end
    local dims = get('osd-dimensions')
    if not dims or not primary_visible or not custom then primary_overlay:remove(); return end
    placed_subtitle(primary_overlay, dims, get('sub-text', ''), primary_x, get('sub-pos', 100),
        get('sub-font', 'Vazirmatn'), get('sub-scale', 1), get('sub-color', '#FFE7A3'),
        primary_edge and -3 or 0)
end

local function is_primary_visible()
    if primary_exact then return primary_visible end
    return get('sub-visibility')
end

local function set_primary(visible)
    primary_visible = visible
    if not primary_exact then set('sub-visibility', visible) end
    update_primary()
end

local function update_secondary()
    local track = selected('secondary-sid')
    local replay = segment and segment.bilingual and segment or nil
    local show = secondary_visible or reveal_timer ~= nil or replay ~= nil
    local graphical = track and bitmap_codecs[track.codec]
    if get('secondary-sub-visibility') ~= (show and graphical == true) then
        set('secondary-sub-visibility', show and graphical == true)
    end
    local text = show and track and not graphical and (replay and replay.translation or get('secondary-sub-text', ''))
    local dims = get('osd-dimensions')
    if not text or text == '' or not dims then secondary_overlay:remove(); return end
    local scale = get('secondary-sub-scale', 1)
    local pos = get('secondary-sub-pos', 3)
    if secondary_exact then
        if secondary_edge then pos = math.min(100, pos + 6.25) end
        placed_subtitle(secondary_overlay, dims, text, secondary_x, pos, opts.secondary_font, scale,
            opts.secondary_color, secondary_edge and 3 or 0)
    else
        local height = math.max(0, dims.h - dims.mt - dims.mb)
        if height == 0 then height = dims.h end
        local y = dims.mt + height * math.min(pos, 100) / 100 + dims.h * 0.026
        draw_subtitle(secondary_overlay, dims, text, dims.w / 2, y, 8,
            opts.secondary_font, scale, opts.secondary_color)
    end
end

local function hide_reveal()
    if reveal_timer then reveal_timer:kill() end
    if reveal_primary_before ~= nil then set_primary(reveal_primary_before) end
    reveal_timer, reveal_primary_before = nil, nil
    update_secondary()
    status()
end

local function reveal()
    if get('secondary-sid', 'no') == 'no' and mode ~= 'Listening' then return end
    if reveal_timer then reveal_timer:kill() end
    if mode == 'Listening' then
        if reveal_primary_before == nil then reveal_primary_before = is_primary_visible() end
        set_primary(true)
    end
    reveal_timer = mp.add_timeout(math.max(1, opts.reveal_seconds), hide_reveal)
    update_secondary()
    status()
end

local function set_secondary(visible)
    hide_reveal()
    secondary_visible = visible
    update_secondary()
    status()
end

local function clear_segment()
    local was_active = segment
    segment = nil
    if was_active then
        set('ab-loop-a', 'no')
        set('ab-loop-b', 'no')
        if was_active.bilingual then update_secondary() end
    end
end

local function set_mode(new_mode, quiet)
    clear_segment()
    autopause = false
    last_pause = nil
    mode = new_mode
    hide_reveal()
    set_primary(new_mode ~= 'Listening')
    set_secondary(new_mode == 'Study')
    if new_mode == 'Cinema' then set('speed', 1) end
    if work_timer then work_timer:stop() end
    if not quiet then notice(new_mode .. ' mode') end
end

local function assign(property, id)
    local other = property == 'sid' and 'secondary-sid' or 'sid'
    if id ~= 'no' and get(other) == id then set(other, 'no') end
    set(property, id)
    if property == 'sid' and id ~= 'no' then set_primary(true) end
    if property == 'secondary-sid' and id ~= 'no' and mode == 'Study' then set_secondary(true) end
end

local function choose_defaults(loaded)
    local tracks = subtitles()
    local en, fa
    for _, track in ipairs(tracks) do
        local lang = language(track)
        if lang == 'en' and not en then en = track.id end
        if lang == 'fa' and not fa then fa = track.id end
    end
    local function first_except(excluded)
        for _, track in ipairs(tracks) do
            if track.id ~= excluded then return track.id end
        end
        return 'no'
    end
    local sid, second = get('sid', 'no'), get('secondary-sid', 'no')
    local primary = en or first_except(fa)
    local secondary = fa or first_except(primary)
    if loaded or type(second) ~= 'number' then
        if sid ~= primary then set('sid', primary) end
        if second ~= secondary then set('secondary-sid', secondary) end
    elseif sid == 'no' or sid == second or (sid == fa and second ~= fa) then
        set('sid', en ~= second and en or first_except(second))
    end
    update_secondary()
end

local function escape_for_input(text)
    return (text or ''):gsub('[\r\n]+', ' '):gsub('^%s+', ''):gsub('%s+$', '')
end

local function dialogue()
    local start = get('sub-start/full') or get('sub-start')
    local finish = get('sub-end/full') or get('sub-end')
    local text = get('sub-text', '')
    if start and finish and finish > start then
        local delay = get('sub-delay', 0)
        return {start = start + delay, finish = finish + delay, text = text,
            persian = get('secondary-sub-text', ''), sid = get('sid')}
    end
end

local function latest()
    local current = dialogue()
    if current then return current end
    if last_dialogue and last_dialogue.sid == get('sid') then return last_dialogue end
end

local function seek(pos)
    local duration = get('duration', math.huge)
    mp.commandv('seek', tostring(math.min(math.max(pos, 0), duration)), 'absolute+exact')
end

local resume_session

local function local_file(path)
    if not path or path == '' then return end
    if path:sub(1, 7) == 'file://' then
        path = path:sub(8):gsub('^localhost/', '/')
        if path:sub(1, 1) ~= '/' then return end
        path = path:gsub('%%(%x%x)', function(hex) return string.char(tonumber(hex, 16)) end)
    elseif path:find('://', 1, true) then
        return
    end
    local normalized = mp.command_native({'normalize-path', path})
    local info = normalized and utils.file_info(normalized)
    if info and info.is_file then return normalized, info.size end
end

local function track_identity(track)
    if not track then return false end
    if track.external then
        local path = local_file(track['external-filename'])
        if not path then return false end
        return {path = path, stream = track['ff-index']}
    end
    return {stream = track['ff-index'], id = track.id}
end

local function selected_subtitles()
    return {
        primary = track_identity(selected('sid')),
        secondary = track_identity(selected('secondary-sid')),
        primary_delay = get('sub-delay', 0),
        secondary_delay = get('secondary-sub-delay', 0),
    }
end

local function same_identity(a, b)
    if type(a) ~= 'table' or type(b) ~= 'table' then return a == b end
    return a.path == b.path and a.stream == b.stream and a.id == b.id
end

local function write_resume(session, profile)
    local result = mp.command_native({
        name = 'subprocess', args = helper_args('resume'),
        stdin_data = utils.format_json({path = session.path, profile = profile}),
        capture_stderr = true, capture_stdout = true, playback_only = false,
    })
    if not result or result.status ~= 0 then
        msg.warn('Could not save playback history', result and result.stderr or '')
    end
end

local function prepare_resume()
    resume_session = nil
    if get('current-tracks/video/image') ~= false or not get('seekable') then return end
    local path, size = local_file(get('path'))
    if not path then return end
    local previous = read_data('resume.json')
    local profile = previous and previous[path]
    local session = {path = path, size = size, had_profile = profile ~= nil}
    if type(profile) == 'table' and profile.size == size then
        session.choice = profile
        session.was_paused = get('pause', false)
        set('pause', true)
    end
    resume_session = session
end

local function restore_track(identity)
    if identity == false then return 'no' end
    if type(identity) ~= 'table' then return end
    local function find()
        for _, track in ipairs(subtitles()) do
            local current = track_identity(track)
            if current and current.path == identity.path
                and (identity.stream == nil or current.stream == identity.stream)
                and (identity.path or identity.stream ~= nil or current.id == identity.id) then
                return track.id
            end
        end
    end
    local id = find()
    local path = not id and local_file(identity.path)
    if path then
        mp.commandv('sub-add', path, 'auto')
        id = find()
    end
    return id
end

local function subtitle_signature()
    local identifiers = {}
    for _, track in ipairs(subtitles()) do
        identifiers[#identifiers + 1] = track['external-filename'] or tostring(track.id)
    end
    return table.concat(identifiers, string.char(31))
end

local function resolve_resume(choice, generation)
    local session = resume_session
    if tonumber(generation) ~= clip_generation or not session or not session.choice then return end
    local profile = session.choice
    session.choice = nil
    if choice == 'continue' then
        local original_primary = get('sid', 'no')
        local original_secondary = get('secondary-sid', 'no')
        local primary = restore_track(profile.primary) or original_primary
        local secondary = restore_track(profile.secondary) or original_secondary
        set('secondary-sid', 'no')
        set('sid', primary)
        set('secondary-sid', secondary ~= primary and secondary or 'no')
        set('sub-delay', tonumber(profile.primary_delay) or 0)
        set('secondary-sub-delay', tonumber(profile.secondary_delay) or 0)
        if refresh_tracks then refresh_tracks:kill(); refresh_tracks = nil end
        track_signature = subtitle_signature()
        update_primary()
        update_secondary()
        local position = tonumber(profile.position) or 0
        if position > 0 then seek(position) end
    elseif choice == 'reset' then
        write_resume(session)
        session.had_profile = false
        seek(0)
    end
    set('pause', session.was_paused)
end

local function show_resume_choice()
    local session = resume_session
    if not session then return end
    session.initial_subtitles = selected_subtitles()
    if not session.choice then return end
    local position = tonumber(session.choice.position) or 0
    local title = position > 0 and ('Continue from ' .. time_label(position)) or 'Use previous settings'
    local token = tostring(clip_generation)
    local function choose(choice)
        return {'script-message-to', mp.get_script_name(), 'resolve-resume', choice, token}
    end
    mp.commandv('script-message-to', 'uosc', 'open-menu', utils.format_json({
        type = 'learning-resume', title = 'Continue or start over?', search_style = 'disabled',
        items = {
            {title = title, hint = 'Saved subtitles and timing', value = choose('continue')},
            {title = 'Start over', hint = 'Cinema defaults', value = choose('reset')},
        },
        on_close = choose('dismiss'),
    }))
end

local function finish_resume()
    local session = resume_session
    resume_session = nil
    if not session then return end
    if session.choice then
        mp.commandv('script-message-to', 'uosc', 'close-menu', 'learning-resume')
        set('pause', session.was_paused)
        return
    end
    local initial = session.initial_subtitles
    if not initial then return end
    local profile = selected_subtitles()
    local position = dialogue_panel and dialogue_panel.position or get('time-pos', 0)
    profile.position = get('eof-reached') and 0 or math.max(0, position)
    profile.size = session.size
    local changed = not same_identity(profile.primary, initial.primary)
        or not same_identity(profile.secondary, initial.secondary)
        or math.abs(profile.primary_delay - initial.primary_delay) >= 0.001
        or math.abs(profile.secondary_delay - initial.secondary_delay) >= 0.001
    if profile.position >= 1 or changed then
        write_resume(session, profile)
    elseif session.had_profile then
        write_resume(session)
    end
end

local function tick()
    local pos = get('time-pos')
    if dialogue_panel then
        local panel = dialogue_panel
        if panel.preview and pos and not get('seeking') and pos >= panel.preview_end then
            panel.preview = false
            set('pause', true)
            seek(panel.position)
            work_timer:stop()
        end
        return
    end
    if not pos or get('pause') or get('seeking') then return end
    if segment and segment.bilingual then
        if pos >= segment.finish or pos < segment.start - 0.15 then
            last_pause = segment.finish
            clear_segment()
            status()
        end
    elseif segment and segment.remaining and pos >= segment.finish - 0.055 then
        segment.remaining = segment.remaining - 1
        if segment.remaining > 0 then
            seek(segment.start + 0.015)
            return
        end
        clear_segment()
        status()
    end
    if autopause and not segment then
        local line = dialogue()
        if line and line.finish ~= last_pause and pos >= line.finish - 0.11 and pos < line.finish then
            last_pause = line.finish
            set('pause', true)
        end
    end
    if not autopause and not segment then work_timer:stop() end
end

work_timer = mp.add_periodic_timer(0.035, tick)
work_timer:stop()

local function start_segment(line, count, bilingual, translation)
    if not line then notice('No dialogue available'); return end
    clear_segment()
    last_pause = nil
    segment = {start = math.max(0, line.start), finish = line.finish, remaining = count,
        bilingual = bilingual, translation = translation}
    if not count then
        set('ab-loop-a', segment.start)
        set('ab-loop-b', segment.finish)
    else
        work_timer:resume()
    end
    seek(segment.start + 0.014)
    set('pause', false)
    if bilingual then update_secondary() end
    status()
    if not bilingual then
        notice(count and (count == 1 and 'Replaying dialogue' or 'Repeating dialogue ×' .. count) or 'Dialogue loop on')
    end
end

local function move_dialogue(direction)
    if get('sid', 'no') == 'no' then return end
    if segment then clear_segment(); status() end
    mp.commandv('sub-seek', tostring(direction))
end

local function remember_dialogue()
    local line = dialogue()
    if line then last_dialogue = line end
end

local function subtitle_line(path, secondary, callback)
    local track = selected(secondary and 'secondary-sid' or 'sid')
    if not track or bitmap_codecs[track.codec] then callback(nil); return end
    local external = track['external-filename']
    local source = external or path
    local stream = not external and track['ff-index'] or nil
    if not source or source:find('://', 1, true) then callback(nil); return end
    local key = table.concat({source, tostring(stream), tostring(track_generation)}, '\n')
    if transcripts[key] then callback(transcripts[key]); return end
    local generation = clip_generation
    helper('transcript', {path = source, stream = stream, encoding = external and get('sub-codepage') or nil},
        function(ok, result)
            local entries = ok and utils.parse_json(result.stdout) or nil
            if generation ~= clip_generation then return end
            if entries and #entries > 0 then
                transcripts[key] = entries
                callback(entries)
            else
                local recent = get(secondary and 'secondary-sub-lines' or 'sub-lines')
                callback(recent and #recent > 0 and recent or nil)
            end
        end)
end

local function dialogue_for_reveal()
    local current = dialogue()
    if current then return current end
    local pos, delay = get('time-pos', 0), get('sub-delay', 0)
    local best
    for _, line in ipairs(get('sub-lines', {})) do
        if line['end'] and line['end'] > line.start then
            local start, finish = line.start + delay, line['end'] + delay
            if start <= pos and pos - finish <= 12 and (not best or start > best.start) then
                best = {start = start, finish = finish, text = line.text}
            end
        end
    end
    local previous = latest()
    if previous and previous.start <= pos and pos - previous.finish <= 12
        and (not best or previous.start >= best.start) then
        return previous
    end
    return best
end

local function match_translation(line, lines)
    -- Compare the real presentation windows after applying each track's own delay.
    local delay = get('secondary-sub-delay', 0)
    local length = line.finish - line.start
    local matches, best = {}, nil
    for _, translated in ipairs(lines or {}) do
        if translated['end'] and translated.text and translated.text ~= '' then
            local start, finish = translated.start + delay, translated['end'] + delay
            local span = finish - start
            local overlap = math.min(finish, line.finish) - math.max(start, line.start)
            if span > 0 and overlap >= math.min(0.12, length / 3, span / 3) then
                local match = {start = start, text = translated.text, overlap = overlap}
                local center = (start + finish) / 2
                if (center >= line.start and center <= line.finish)
                    or overlap >= 0.6 * math.min(span, length) then
                    matches[#matches + 1] = match
                end
                if not best or overlap > best.overlap then best = match end
            end
        end
    end
    if #matches == 0 then return best and best.text end
    table.sort(matches, function(a, b) return a.start < b.start end)
    local parts, seen = {}, {}
    for _, match in ipairs(matches) do
        if not seen[match.text] then
            parts[#parts + 1] = match.text
            seen[match.text] = true
        end
    end
    return table.concat(parts, '\n')
end

local bilingual_request = 0
local function replay_persian()
    local line = dialogue_for_reveal()
    if not line then return end
    bilingual_request = bilingual_request + 1
    local request, generation = bilingual_request, clip_generation
    local sid, secondary_sid = get('sid'), get('secondary-sid')
    local function play(translation)
        if request ~= bilingual_request or generation ~= clip_generation
            or sid ~= get('sid') or secondary_sid ~= get('secondary-sid') then return end
        if reveal_timer then hide_reveal() end
        start_segment(line, 1, true, translation or (line.persian ~= '' and line.persian or nil))
    end
    local translation = match_translation(line, get('secondary-sub-lines'))
    if translation or type(secondary_sid) ~= 'number' then
        play(translation)
    else
        subtitle_line(get('path'), true, function(lines) play(match_translation(line, lines)) end)
    end
end

local function show_transcript(secondary)
    subtitle_line(get('path'), secondary, function(lines)
        if not lines then notice('No text transcript available'); return end
        local entries = {}
        local delay = get(secondary and 'secondary-sub-delay' or 'sub-delay', 0)
        local current = get('time-pos', 0)
        for _, line in ipairs(lines) do
            if line.start and line.text and line.text ~= '' then
                local target = line.start + delay
                local entry = item(escape_for_input(line.text), 'seek-line', target, time_label(target))
                entry.active = current >= target and current < (line['end'] or line.start + 2) + delay
                entries[#entries + 1] = entry
            end
        end
        menu('transcript', secondary and 'Secondary transcript' or 'Primary transcript', entries, true)
    end)
end

local function replay_previous()
    local current = dialogue()
    local cutoff = current and current.start - 0.075 or get('time-pos', 0) - 0.075
    subtitle_line(get('path'), false, function(lines)
        local previous
        local delay = get('sub-delay', 0)
        for _, line in ipairs(lines or {}) do
            if line.start + delay < cutoff and line['end'] and line['end'] > line.start then
                if not previous or line.start + delay > previous.start then
                    previous = {start = line.start + delay, finish = line['end'] + delay}
                end
            end
        end
        start_segment(previous, 1)
    end)
end

local function track_label(track)
    local name = track.title or (track['external-filename'] or ''):match('[^/]+$') or 'Subtitle track'
    local lang = language(track) or track.lang
    return string.format('%s%s', name, lang and (' · ' .. lang) or '')
end

local function track_menu(role)
    local property = role == 'primary' and 'sid' or 'secondary-sid'
    local current = get(property)
    local entries = {item('Disable track', 'assign-' .. role, 'no')}
    for _, track in ipairs(subtitles()) do
        local entry = item(track_label(track), 'assign-' .. role, track.id, '#' .. track.id)
        entry.active = track.id == current
        entries[#entries + 1] = entry
    end
    menu(role, role == 'primary' and 'Primary · English' or 'Secondary · Persian', entries)
end

local function subtitle_menu()
    local a, b = selected('sid'), selected('secondary-sid')
    local entries = {
        item('Subtitle Sync Studio…', 'sync-studio', nil, '2-column window · Ctrl+Shift+S'),
        item('Translate & Generate subtitles…', 'sub-generate', nil, 'EN↔FA / Audio · Ctrl+Shift+G'),
        item('Quick sync panel (inside mpv)…', 'sync-studio-inline'),
        item('Add subtitle files…', 'add-subtitles', nil, 'Ctrl+Shift+O'),
        item('Choose primary / English', 'choose-primary', nil, a and track_label(a)),
        item('Choose secondary / Persian', 'choose-secondary', nil, b and track_label(b)),
        item('Primary visibility', 'toggle-primary', nil, bool_label(is_primary_visible()) .. ' · F1'),
        item('Replay with Persian translation', 'replay-persian', nil, 'F2'),
        item('Keep Persian subtitles visible', 'toggle-secondary', nil, bool_label(secondary_visible) .. ' · Shift+F2'),
        item('Temporarily reveal subtitles', 'reveal', nil, 'Ctrl+Shift+D'),
        item('Place English with mouse…', 'place-subtitle', 'primary'),
        item('Place Persian with mouse…', 'place-subtitle', 'secondary'),
        item('Top & bottom (symmetric)', 'symmetric-positions'),
        item('Reset subtitle positions', 'reset-positions'),
        item('Swap primary and secondary', 'swap'),
        item('Primary timing and size', 'sync-primary', nil, string.format('%+.2f s', get('sub-delay', 0))),
        item('Secondary timing and size', 'sync-secondary', nil, string.format('%+.2f s', get('secondary-sub-delay', 0))),
        item('Shift BOTH subtitles (delay)', 'sync-both', nil, string.format('%+.1f / %+.1f s', get('sub-delay', 0), get('secondary-sub-delay', 0))),
    }
    if a and a.external then entries[#entries + 1] = item('Reload primary file', 'reload', a.id) end
    if b and b.external then entries[#entries + 1] = item('Reload secondary file', 'reload', b.id) end
    menu('subtitles', 'Subtitles', entries)
end

local styling = {'sub-scale', 'sub-pos', 'secondary-sub-scale', 'secondary-sub-pos', 'sub-color'}

local function load_appearance()
    local saved = read_data('appearance.json')
    if not saved then return end
    for _, prop in ipairs(styling) do
        if saved[prop] ~= nil then set(prop, saved[prop]) end
    end
    if type(saved.secondary_color) == 'string' then opts.secondary_color = saved.secondary_color end
    if type(saved.primary_x) == 'number' then primary_x = math.min(92, math.max(8, saved.primary_x)) end
    if type(saved.secondary_x) == 'number' then secondary_x = math.min(92, math.max(8, saved.secondary_x)) end
    primary_exact, secondary_exact = saved.primary_exact == true, saved.secondary_exact == true
    primary_edge, secondary_edge = saved.primary_edge == true, saved.secondary_edge == true
    update_primary()
    update_secondary()
end

local function save_appearance()
    if preference_timer then preference_timer:kill() end
    preference_timer = mp.add_timeout(0.12, function()
        preference_timer = nil
        local values = {secondary_color = opts.secondary_color, primary_x = primary_x, secondary_x = secondary_x,
            primary_exact = primary_exact, secondary_exact = secondary_exact,
            primary_edge = primary_edge, secondary_edge = secondary_edge}
        for _, prop in ipairs(styling) do values[prop] = get(prop) end
        helper('preferences', values, function(ok)
            if not ok then notice('Could not save subtitle appearance') end
        end)
    end)
end

local function mouse_position()
    local dims, mouse = get('osd-dimensions'), get('mouse-pos')
    if not dims or not mouse or dims.w < 1 or dims.h < 1 or mouse.x < 0 or mouse.y < 0
        or mouse.x > dims.w or mouse.y > dims.h then return end
    local x = math.min(92, math.max(8, 100 * mouse.x / dims.w))
    local y = math.min(95, math.max(5, 100 * mouse.y / dims.h))
    return dims, x, y
end

local function position_preview()
    if not placement then return end
    local dims, x, y = mouse_position()
    if not dims then return end
    local secondary = placement == 'secondary'
    local example = secondary and 'نمونهٔ زیرنویس فارسی' or 'English subtitle preview'
    local font = secondary and opts.secondary_font or get('sub-font', 'Vazirmatn')
    local scale = secondary and get('secondary-sub-scale', 1) or get('sub-scale', 1)
    local color = secondary and opts.secondary_color or get('sub-color', '#FFE7A3')
    placed_subtitle(position_overlay, dims, example, x, y, font, scale, color)
end

local function stop_placement()
    if not placement then return end
    placement = nil
    position_overlay:remove()
    mp.unobserve_property(position_preview)
    mp.remove_key_binding('learning-position-click')
    mp.remove_key_binding('learning-position-cancel')
    set('window-dragging', previous_window_dragging)
    previous_window_dragging = nil
end

local function place_subtitle(which)
    if (which ~= 'primary' and which ~= 'secondary') or not get('path') then return end
    stop_placement()
    placement = which
    previous_window_dragging = get('window-dragging', true)
    set('window-dragging', false)
    mp.add_forced_key_binding('ESC', 'learning-position-cancel', function()
        stop_placement()
        notice('Subtitle placement canceled')
    end)
    mp.add_forced_key_binding('MBTN_LEFT', 'learning-position-click', function(event)
        if event.event ~= 'down' and event.event ~= 'press' then return end
        local dims, x, y = mouse_position()
        if not dims then return end
        if placement == 'primary' then
            primary_visible = is_primary_visible()
            primary_x, primary_exact, primary_edge = x, true, false
            set('sub-pos', y)
        else
            secondary_x, secondary_exact, secondary_edge = x, true, false
            set('secondary-sub-pos', y)
        end
        stop_placement()
        update_primary()
        update_secondary()
        save_appearance()
        notice('Subtitle position saved')
    end, {complex = true})
    mp.observe_property('mouse-pos', 'native', position_preview)
    mp.osd_message('Click to place the subtitle · Esc to cancel', 5)
end

local function reset_positions()
    stop_placement()
    local visible = is_primary_visible()
    primary_x, secondary_x, primary_exact, secondary_exact = 50, 50, false, false
    primary_edge, secondary_edge = false, false
    set('sub-pos', 100)
    set('secondary-sub-pos', 3)
    set_primary(visible)
    update_secondary()
    save_appearance()
    notice('Default subtitle positions restored')
end

local function symmetric_positions()
    stop_placement()
    primary_visible = is_primary_visible()
    primary_x, secondary_x, primary_exact, secondary_exact = 50, 50, true, true
    primary_edge, secondary_edge = true, true
    set('sub-pos', 97)
    set('secondary-sub-pos', 3)
    update_primary()
    update_secondary()
    save_appearance()
    notice('Symmetric subtitle positions saved')
end

local function change_color(which)
    input.get({prompt = 'Subtitle color (RRGGBB)', submit = function(text)
        local color = text:match('^#?(%x%x%x%x%x%x)$')
        if not color then notice('Enter a six-digit RGB color'); return end
        if which == 'secondary' then
            opts.secondary_color = color
            update_secondary()
        else
            set('sub-color', '#' .. color)
        end
        save_appearance()
    end})
end

local function delay_notice(which)
    if which == 'both' then
        notice(string.format('Subtitles delay: %+.2f s / %+.2f s', get('sub-delay', 0), get('secondary-sub-delay', 0)))
    elseif which == 'secondary' then
        notice(string.format('Persian subtitle delay: %+.2f s', get('secondary-sub-delay', 0)))
    else
        notice(string.format('English subtitle delay: %+.2f s', get('sub-delay', 0)))
    end
end

local function shift_delay(which, delta, exact)
    local function apply(prop)
        if exact then set(prop, delta)
        else set(prop, (get(prop, 0) or 0) + delta) end
    end
    if which == 'both' then
        apply('sub-delay')
        apply('secondary-sub-delay')
    elseif which == 'secondary' then
        apply('secondary-sub-delay')
    else
        apply('sub-delay')
    end
    delay_notice(which)
end

local function sync_menu(which)
    local label = which == 'both' and 'Both subtitles (sync)'
        or (which == 'secondary' and 'Secondary subtitles' or 'Primary subtitles')
    local delay = which == 'both'
        and string.format('%+.2f / %+.2f s', get('sub-delay', 0), get('secondary-sub-delay', 0))
        or string.format('%+.2f s', get((which == 'secondary' and 'secondary-' or '') .. 'sub-delay', 0))
    local act = 'sync-' .. which .. '-adjust'
    local entries = {
        item('Earlier by 5.0 s', act, 'sub-delay,-5', delay),
        item('Earlier by 1.0 s', act, 'sub-delay,-1', which == 'primary' and (delay .. ' · Z') or delay),
        item('Earlier by 0.5 s', act, 'sub-delay,-0.5', which == 'secondary' and (delay .. ' · Alt+Z') or delay),
        item('Earlier by 0.1 s', act, 'sub-delay,-0.1', which == 'primary' and (delay .. ' · z') or delay),
        item('Later by 0.1 s', act, 'sub-delay,0.1', which == 'primary' and (delay .. ' · x') or delay),
        item('Later by 0.5 s', act, 'sub-delay,0.5', which == 'secondary' and (delay .. ' · Alt+X') or delay),
        item('Later by 1.0 s', act, 'sub-delay,1', which == 'primary' and (delay .. ' · X') or delay),
        item('Later by 5.0 s', act, 'sub-delay,5', delay),
        item('Shift by custom seconds…', 'sync-prompt-shift', which, 'e.g. -2.5 or 1.2'),
        item('Set exact delay (seconds)…', 'sync-prompt-exact', which, 'e.g. -3 or 0.75'),
        item('Reset timing (0.00 s)', act, 'sub-delay,reset', delay),
    }
    if which ~= 'both' then
        entries[#entries + 1] = item('Increase size', act, 'sub-scale,0.05')
        entries[#entries + 1] = item('Decrease size', act, 'sub-scale,-0.05')
        entries[#entries + 1] = item('Reset size (1.0×)', act, 'sub-scale,reset')
        entries[#entries + 1] = item('Move up', act, 'sub-pos,-1')
        entries[#entries + 1] = item('Move down', act, 'sub-pos,1')
        entries[#entries + 1] = item('Set text color…', 'change-color', which)
    end
    menu('sync', label, entries)
end

local function adjustment(which, arg)
    if not arg then return end
    local field, amount = arg:match('^(sub%-%a+),(.+)$')
    if field ~= 'sub-delay' and field ~= 'sub-scale' and field ~= 'sub-pos' then return end
    if field == 'sub-delay' then
        if amount == 'reset' then shift_delay(which, 0, true)
        elseif tonumber(amount) then shift_delay(which, tonumber(amount), false) end
        sync_menu(which)
        return
    end
    if which == 'both' then return end
    local prop = (which == 'secondary' and 'secondary-' or '') .. field
    if amount == 'reset' then
        set(prop, field == 'sub-scale' and 1 or 0)
        save_appearance()
    elseif tonumber(amount) then
        local value = get(prop, 0) + tonumber(amount)
        if field == 'sub-pos' then value = math.min(100, math.max(0, value)) end
        if field == 'sub-scale' then value = math.min(3, math.max(0.35, value)) end
        set(prop, value)
        save_appearance()
    end
    sync_menu(which)
end

local function prompt_sync_delay(which, exact)
    local current = which == 'secondary' and get('secondary-sub-delay', 0) or get('sub-delay', 0)
    local title = exact
        and string.format('Set exact %s delay in seconds (current: %+.2f)', which, current)
        or string.format('Shift %s delay by seconds (e.g. -2.5 or +1.5)', which)
    input.get({prompt = title, default_text = exact and string.format('%.2f', current) or '', submit = function(text)
        local val = tonumber((text or ''):gsub('^%s+', ''):gsub('%s+$', ''))
        if not val then notice('Enter a valid number (e.g. -1.5 or 2)'); return end
        shift_delay(which, val, exact)
    end})
end

local function add_files()
    if dialog_request then return end
    if not get('path') then notice('Open a video before adding subtitles'); return end
    local generation = clip_generation
    local path = get('path', '')
    local directory = path:match('^(.*/)[^/]+$')
    local separator = string.char(31)
    local args = {'zenity', '--file-selection', '--multiple', '--separator=' .. separator,
        '--title=Add subtitle files', '--file-filter=Subtitles | *.srt *.SRT *.ass *.ASS *.ssa *.SSA *.vtt *.VTT',
        '--file-filter=All files | *'}
    if directory and directory:sub(1, 1) == '/' then args[#args + 1] = '--filename=' .. directory end
    dialog_request = subprocess(args, nil, function(ok, result)
        dialog_request = nil
        if not ok or generation ~= clip_generation then return end
        local output = result.stdout:gsub('\n$', '')
        local count = 0
        for file in output:gmatch('[^' .. separator .. ']+') do
            local result_add = mp.commandv('sub-add', file, 'auto')
            if result_add then count = count + 1 end
        end
        choose_defaults(false)
        if count > 0 then notice(tostring(count) .. ' subtitle file(s) added') end
    end)
end

local function copy(secondary)
    local text = get(secondary and 'secondary-sub-text' or 'sub-text', '')
    if text and text ~= '' then
        local success = set('clipboard/text', text)
        if success then notice('Subtitle copied') else notice('Clipboard is unavailable') end
    else
        notice('No current subtitle to copy')
    end
end

local function submit_dictionary(initial)
    input.get({prompt = 'Offline dictionary', default_text = initial or '', submit = function(word)
        word = escape_for_input(word)
        if word == '' then return end
        helper('lookup', {word = word}, function(ok, result)
            if not ok then notice('Offline dictionary could not be read'); return end
            subprocess({'zenity', '--text-info', '--title=Offline dictionary — ' .. word,
                '--width=620', '--height=420', '--font=Vazirmatn 13'}, result.stdout, function() end)
        end)
    end})
end

local function dialogue_words(line)
    local words, seen = {}, {}
    for term in line:gmatch("[A-Za-z][A-Za-z'%-]*") do
        term = term:gsub("'$", '')
        if not seen[term:lower()] then
            seen[term:lower()] = true
            words[#words + 1] = term
        end
    end
    return words
end

local function dictionary()
    local choices = {item('Type a word or expression…', 'dictionary-input')}
    for _, word in ipairs(dialogue_words(get('sub-text', ''))) do
        choices[#choices + 1] = item(word, 'lookup-term', word)
    end
    if #choices == 1 then submit_dictionary() else menu('dictionary', 'Offline dictionary', choices) end
end

local function open_google_translation(text)
    if text == '' then return end
    local escaped = text:gsub('([^%w%-%._~])', function(char) return string.format('%%%02X', char:byte()) end)
    subprocess({'xdg-open', 'https://translate.google.com/?sl=en&tl=fa&op=translate&text=' .. escaped}, nil,
        function(ok) if not ok then notice('Could not open the browser') end end)
end

local function open_translation()
    local line = dialogue()
    input.get({prompt = 'Online translation · opens Google Translate',
        default_text = escape_for_input(line and line.text), submit = open_google_translation})
end

local dialogue_menu_type = 'learning-dialogue'

local function panel_action(title, name, value, hint)
    local entry = item(title, name, value, hint)
    entry.keep_open = true
    return entry
end

local function text_columns(text)
    return select(2, text:gsub('[^\128-\191]', ''))
end

local function append_panel_text(entries, text, align, bold)
    local dimensions = get('osd-dimensions', {})
    local limit = math.min(48, math.max(18, math.floor((dimensions.w or 600) / 14)))
    for paragraph in text:gmatch('[^\r\n]+') do
        local row, length = '', 0
        for word in paragraph:gmatch('%S+') do
            local columns = text_columns(word)
            if length > 0 and length + columns + 1 > limit then
                entries[#entries + 1] = {title = row, selectable = false, align = align, bold = bold}
                row, length = '', 0
            end
            row = row == '' and word or (row .. ' ' .. word)
            length = length == 0 and columns or length + columns + 1
        end
        if row ~= '' then
            entries[#entries + 1] = {title = row, selectable = false, align = align, bold = bold}
        end
    end
end

local function render_dialogue_panel(opening)
    local panel = dialogue_panel
    if not panel then return end
    local entries, title = {}, 'Dialogue'
    if panel.word then
        title = 'Dictionary · ' .. panel.word
        entries[1] = panel_action('Back to dialogue', 'dialogue-back')
        append_panel_text(entries, panel.definition or 'Looking up word…')
    else
        append_panel_text(entries, panel.line.text, 'left', true)
        if panel.translation then
            entries[#entries + 1] = {title = panel.translation_source, selectable = false, muted = true}
            append_panel_text(entries, panel.translation, 'right')
        elseif panel.translating then
            entries[#entries + 1] = {title = 'Translating sentence…', selectable = false}
        else
            entries[#entries + 1] = panel_action('Translate sentence to Persian', 'dialogue-translate', nil, 'Online · Free')
            if panel.translation_failed then
                entries[#entries + 1] = {title = 'Online translation unavailable', selectable = false, muted = true}
                entries[#entries + 1] = panel_action('Open Google Translate', 'dialogue-translate-browser')
            end
        end
        -- On-demand AI sentence explanation (never called automatically)
        if panel.ai then
            local hdr = 'AI · ' .. (panel.ai.model and panel.ai.model ~= '' and panel.ai.model or 'AI') .. (panel.ai.cached and ' (cached)' or '')
            entries[#entries + 1] = {title = hdr, selectable = false, muted = true}
            if panel.ai.en and panel.ai.en ~= '' then
                append_panel_text(entries, panel.ai.en, 'left')
            end
            if panel.ai.note and panel.ai.note ~= '' then
                entries[#entries + 1] = {title = 'Tip: ' .. escape_for_input(panel.ai.note), selectable = false, muted = true}
            end
            if panel.ai.fa and panel.ai.fa ~= '' then
                append_panel_text(entries, panel.ai.fa, 'right')
            end
            entries[#entries + 1] = panel_action('Copy AI explanation', 'dialogue-ai-copy')
        elseif panel.ai_loading then
            entries[#entries + 1] = {title = 'Asking AI…', selectable = false, muted = true}
        else
            entries[#entries + 1] = panel_action('Explain & translate with AI', 'dialogue-ai', nil, 'On demand · Ctrl+E')
            if panel.ai_error then
                entries[#entries + 1] = {title = 'AI error: ' .. escape_for_input(panel.ai_error), selectable = false, muted = true}
                entries[#entries + 1] = item('Open AI settings…', 'ai-settings')
            end
        end
        if get('current-tracks/audio') then
            entries[#entries + 1] = panel_action('Play dialogue audio', 'dialogue-audio', nil, 'Original film audio')
        end
        entries[#entries + 1] = {
            title = panel.was_paused and 'Close' or 'Resume playback',
            value = {'script-message-to', 'uosc', 'close-menu', dialogue_menu_type}, keep_open = true,
        }
        entries[#entries + 1] = {title = 'Click a word · Dictionary (no AI)', selectable = false, muted = true}
        for _, word in ipairs(dialogue_words(panel.line.text)) do
            entries[#entries + 1] = panel_action(word, 'dialogue-word', word)
        end
    end
    mp.commandv('script-message-to', 'uosc', opening and 'open-menu' or 'update-menu', utils.format_json({
        type = dialogue_menu_type, title = title, items = entries, search_style = 'disabled',
        on_close = action('dialogue-closed', panel.id),
    }))
end

local function open_dialogue_panel()
    if dialogue_panel or placement or (resume_session and resume_session.choice) then return end
    local line = is_primary_visible() and dialogue()
    local position = get('time-pos')
    if not line or not position or escape_for_input(line.text) == '' then return end
    dialogue_panel_serial = dialogue_panel_serial + 1
    local translation = match_translation(line, get('secondary-sub-lines'))
        or (line.persian and line.persian ~= '' and line.persian or nil)
    dialogue_panel = {
        id = dialogue_panel_serial, line = line, position = position, was_paused = get('pause', false),
        translation = translation, translation_source = 'Persian subtitle',
    }
    set('pause', true)
    work_timer:stop()
    render_dialogue_panel(true)
end

local function close_dialogue_panel(token, unloading)
    local panel = dialogue_panel
    if not panel or panel.id ~= tonumber(token) then return end
    dialogue_panel = nil
    if panel.preview and not unloading then
        set('pause', true)
        seek(panel.position)
    end
    if panel.loop_a ~= nil and not unloading then
        set('ab-loop-a', panel.loop_a)
        set('ab-loop-b', panel.loop_b)
    end
    set('pause', panel.was_paused)
    if not unloading and (autopause or (segment and (segment.remaining or segment.bilingual))) then
        work_timer:resume()
    end
end

local function play_panel_audio()
    local panel = dialogue_panel
    if not panel or not get('current-tracks/audio') then return end
    if panel.loop_a == nil then
        panel.loop_a, panel.loop_b = get('ab-loop-a', 'no'), get('ab-loop-b', 'no')
        set('ab-loop-a', 'no')
        set('ab-loop-b', 'no')
    end
    panel.preview = true
    panel.preview_end = math.min(panel.line.finish, get('duration', math.huge) - 0.08)
    seek(panel.line.start + 0.014)
    set('pause', false)
    work_timer:resume()
end

local function lookup_panel_word(word)
    local panel = dialogue_panel
    if not panel or not word then return end
    panel.word, panel.definition = word, nil
    render_dialogue_panel()
    helper('lookup', {word = word}, function(ok, result)
        if dialogue_panel ~= panel or panel.word ~= word then return end
        panel.definition = ok and result.stdout or 'The offline dictionary could not be read.'
        render_dialogue_panel()
    end)
end

local function translate_panel_line()
    local panel = dialogue_panel
    if not panel or panel.translation or panel.translating then return end
    panel.translating, panel.translation_failed = true, false
    render_dialogue_panel()
    helper('translate', {text = panel.line.text}, function(ok, result)
        if dialogue_panel ~= panel then return end
        panel.translating = false
        panel.translation_failed = not ok
        if ok then
            panel.translation = escape_for_input(result.stdout)
            panel.translation_source = 'Persian translation · Online'
        end
        render_dialogue_panel()
    end)
end

local ai_settings_menu

local function explain_panel_ai()
    local panel = dialogue_panel
    if not panel or panel.ai or panel.ai_loading then return end
    panel.ai_loading, panel.ai_error = true, nil
    render_dialogue_panel()
    helper('ai-explain', {text = panel.line.text}, function(ok, result)
        if dialogue_panel ~= panel then return end
        panel.ai_loading = false
        local data = ok and utils.parse_json(result.stdout) or nil
        if data and data.ok then
            panel.ai = data
            render_dialogue_panel()
        elseif data and data.error == 'no-key' then
            panel.ai_error = 'AI provider not configured'
            render_dialogue_panel()
            notice('Configure your AI provider (URL, model, API key) in AI settings')
            ai_settings_menu()
        else
            panel.ai_error = (data and data.error) or (result.stderr and escape_for_input(result.stderr)) or 'AI request failed'
            render_dialogue_panel()
        end
    end)
end

local function ai_explain_current()
    if not dialogue_panel then open_dialogue_panel() end
    if dialogue_panel then
        dialogue_panel.word, dialogue_panel.definition = nil, nil
        explain_panel_ai()
    else
        notice('No current subtitle to explain')
    end
end

local function copy_panel_ai()
    local panel = dialogue_panel
    if not panel or not panel.ai then return end
    local parts = {}
    if panel.ai.en and panel.ai.en ~= '' then parts[#parts + 1] = panel.ai.en end
    if panel.ai.note and panel.ai.note ~= '' then parts[#parts + 1] = 'Tip: ' .. panel.ai.note end
    if panel.ai.fa and panel.ai.fa ~= '' then parts[#parts + 1] = panel.ai.fa end
    if #parts > 0 and set('clipboard/text', table.concat(parts, '\n')) then
        notice('AI explanation copied')
    end
end

ai_settings_menu = function()
    helper('ai-config-get', {}, function(ok, result)
        local cfg = (ok and utils.parse_json(result.stdout)) or {
            baseUrl = '', model = '', reasoningEffort = '', hasApiKey = false,
        }
        local entries = {
            item('Set API key…', 'ai-set-key', nil, cfg.hasApiKey and 'Saved (chmod 600)' or 'Not set'),
        }
        if cfg.hasApiKey then
            entries[#entries + 1] = item('Clear saved API key', 'ai-clear-key')
        end
        entries[#entries + 1] = item('Base URL…', 'ai-set-url', cfg.baseUrl, cfg.baseUrl ~= '' and cfg.baseUrl or 'Not set')
        entries[#entries + 1] = item('Model…', 'ai-set-model-custom', cfg.model, cfg.model ~= '' and cfg.model or 'Not set')
        entries[#entries + 1] = item('Reasoning effort (optional)', 'ai-effort-menu', cfg.reasoningEffort, cfg.reasoningEffort ~= '' and cfg.reasoningEffort or 'default (omit)')
        entries[#entries + 1] = item('Clear AI cache', 'ai-clear-cache')
        menu('ai-settings', 'AI settings (OpenAI-compatible)', entries)
    end)
end

local subtitle_click_section = 'learning-subtitle-click'
local subtitle_click_enabled = false

local function subtitle_click_area()
    local dimensions = get('osd-dimensions')
    local text = get('sub-text', '')
    local track = selected('sid')
    if not dimensions or dimensions.w < 1 or dimensions.h < 1 or text == ''
        or not track or bitmap_codecs[track.codec] or not is_primary_visible()
        or dialogue_panel or placement or get('user-data/uosc/menu/type') then return end
    local width, height = dimensions.w, dimensions.h
    local size = get('sub-font-size', 39) * get('sub-scale', 1) * height / 720
    local position = get('sub-pos', 100)
    local columns, lines = 0, 0
    for row in text:gmatch('[^\r\n]+') do
        columns = math.max(columns, text_columns(row))
        lines = lines + 1
    end
    if lines == 0 then return end
    local box_width = math.min(width, math.max(size * 2, columns * size * 0.53) + 16)
    local box_height = lines * size * 1.15 + 16
    local x = width * (primary_exact and primary_x or 50) / 100
    local y = height * position / 100
    local left = x - box_width / 2
    if primary_exact and primary_x < 25 then left = x - 8 end
    if primary_exact and primary_x > 75 then left = x - box_width + 8 end
    local top = y - box_height / 2
    if not primary_exact then
        local margin = get('sub-margin-y', 34) + get('sub-margin-y-offset', 0)
        top = y - margin * height / 720 + 8 - box_height
    elseif primary_edge then
        top = y + 6 - box_height
    end
    return math.max(0, math.floor(left)), math.max(0, math.floor(top)),
        math.min(width, math.ceil(left + box_width)), math.min(height, math.ceil(top + box_height))
end

local function update_subtitle_click_area()
    local left, top, right, bottom = subtitle_click_area()
    if left then
        mp.set_mouse_area(left, top, right, bottom, subtitle_click_section)
        if not subtitle_click_enabled then mp.enable_key_bindings(subtitle_click_section) end
    elseif subtitle_click_enabled then
        mp.disable_key_bindings(subtitle_click_section)
    end
    subtitle_click_enabled = left ~= nil
end

local function record_line(action_name, vocabulary)
    local line = latest()
    if not line or line.text == '' then notice('No dialogue to save'); return end
    local path = get('path')
    local track = get('current-tracks/audio', {})
    local video = get('current-tracks/video', {})
    helper(action_name, {english = line.text, persian = line.persian, movie = get('media-title', ''),
        timestamp = time_label(line.start), start = line.start, ['end'] = line.finish, path = path,
        audio = track and not track.external and track['ff-index'],
        video = video and not video.external and video['ff-index'], vocabulary = vocabulary}, function(ok, result)
        if ok then notice(action_name == 'save' and 'Sentence saved to CSV' or 'Anki package saved')
        else
            msg.warn(result.stderr or 'Could not save dialogue')
            notice(action_name == 'save' and 'Could not save sentence' or 'Could not export Anki media')
        end
    end)
end

local function learning_menu()
    local entries = {
        item('Open current dialogue', 'dialogue-open', nil, 'Click English subtitle'),
        item('Replay dialogue with Persian translation', 'replay-persian', nil, 'F2'),
        item('Replay current dialogue', 'replay', nil, 'F8'),
        item('Replay previous dialogue', 'replay-previous'),
        item('Previous dialogue', 'previous', nil, 'F3'),
        item('Next dialogue', 'next', nil, 'F4'),
        item('Repeat sentence…', 'repeat-count', nil, tostring(opts.repeats) .. '× default'),
        item('Loop dialogue', 'loop', nil, bool_label(segment ~= nil and segment.remaining == nil) .. ' · F10'),
        item('Auto-pause after lines', 'auto-pause', nil, bool_label(autopause) .. ' · F9'),
        item('Set or clear A–B loop', 'ab'),
        item('Primary transcript', 'transcript', nil, 'F12'),
        item('Secondary transcript', 'transcript-secondary'),
        item('Offline dictionary', 'dictionary', nil, 'Ctrl+D'),
        item('Explain & translate with AI', 'ai-explain-current', nil, 'Ctrl+E · On demand'),
        item('AI settings…', 'ai-settings', nil, 'OpenAI-compatible'),
        item('Translate selected text online…', 'translate'),
        item('Copy English subtitle', 'copy', nil, 'Ctrl+Shift+C'),
        item('Copy Persian subtitle', 'copy-secondary', nil, 'Ctrl+Shift+V'),
        item('Save sentence to CSV', 'save', nil, 'F11'),
        item('Save with a vocabulary note…', 'save-note'),
        item('Export Anki card with audio and image', 'anki'),
        item('Export Anki card with a note…', 'anki-note'),
        item('Open saved words and cards', 'open-data'),
    }
    menu('tools', 'Dialogue and vocabulary · ' .. mode, entries)
end

local function note_prompt(action_name)
    input.get({prompt = 'Vocabulary or context', submit = function(text) record_line(action_name, text) end})
end

local function shortcuts_menu()
    local shortcuts = {
        {'F1', 'Toggle English subtitles'},
        {'F2', 'Replay dialogue with Persian subtitles'},
        {'Shift+F2', 'Toggle continuous Persian subtitles'},
        {'F3 / F4', 'Previous / next dialogue'},
        {'F5 / F6 / F7', 'Playback speed: 0.8× / 1× / 0.6×'},
        {'F8', 'Replay dialogue once'},
        {'F9', 'Toggle auto-pause after dialogue'},
        {'F10', 'Toggle dialogue loop'},
        {'F11', 'Save dialogue to CSV'},
        {'F12', 'Search the subtitle transcript'},
        {'Ctrl+O', 'Open a video'},
        {'Ctrl+Shift+O', 'Add external subtitle files'},
        {'Ctrl+Shift+C', 'Copy the English subtitle'},
        {'Ctrl+Shift+V', 'Copy the Persian subtitle'},
        {'Ctrl+D', 'Open the offline dictionary'},
        {'Ctrl+E', 'Explain & translate dialogue with AI'},
        {'Ctrl+Shift+D', 'Reveal subtitles for 5 seconds'},
        {'z / x', 'English subtitle delay -0.1 s / +0.1 s'},
        {'Z / X', 'English subtitle delay -1.0 s / +1.0 s'},
        {'Alt+z / Alt+x', 'Persian subtitle delay -0.5 s / +0.5 s'},
        {'Ctrl+Alt+z', 'Reset English subtitle delay'},
        {'Ctrl+Shift+S', 'Open Subtitle Sync Studio'},
        {'Ctrl+Shift+G', 'Translate & generate subtitles (EN↔FA / Audio)'},
        {'Shift+A / Ins / Num0 / Ctrl+Shift+A', 'Cycle / choose display aspect ratio'},
        {'Shift+P', 'Toggle Fill / Crop (remove black bars)'},
        {'Alt+1 / Alt+2 / Alt+3', 'Cinema / Study / Listening mode'},
        {'↑ / ↓', 'Volume up / down'},
        {'← / →', 'Seek backward / forward 5 seconds'},
        {'Space', 'Play or pause'},
        {'f', 'Toggle fullscreen'},
        {'Esc', 'Close menu or exit fullscreen'},
    }
    local entries = {}
    for _, row in ipairs(shortcuts) do
        entries[#entries + 1] = {title = row[2], hint = row[1], selectable = false}
    end
    menu('shortcuts', 'Keyboard shortcuts', entries)
end

local function fmt_ms(seconds)
    local neg = seconds < 0
    local a = math.abs(tonumber(seconds) or 0)
    local h = math.floor(a / 3600)
    local m = math.floor(a / 60) % 60
    local s = math.floor(a) % 60
    local ms = math.floor((a - math.floor(a)) * 1000)
    local base = string.format('%02d:%02d.%03d', m, s, ms)
    return (neg and '-' or '') .. (h > 0 and string.format('%02d:', h) or '') .. base
end

local function parse_seconds_or_ms(raw)
    local s = (raw or ''):gsub('^%s+', ''):gsub('%s+$', ''):lower()
    local ms = s:match('^([%+%-]?%d*%.?%d+)%s*ms$')
    if ms then return tonumber(ms) / 1000 end
    local sec = s:match('^([%+%-]?%d*%.?%d+)%s*s?$')
    if sec then return tonumber(sec) end
end

local function slice_near(lines, delay, anchor, count)
    if not lines or #lines == 0 then return {} end
    local best, best_d = 1, math.huge
    for i, line in ipairs(lines) do
        local d = math.abs((line.start or 0) + delay - anchor)
        if d < best_d then best_d = d; best = i end
    end
    local start_i = math.max(1, best - 1)
    local end_i = math.min(#lines, start_i + count - 1)
    start_i = math.max(1, end_i - count + 1)
    local out = {}
    for i = start_i, end_i do
        out[#out + 1] = {idx = i, line = lines[i]}
    end
    return out
end

local aspect_presets = {
    {name = 'Auto (Original)', ratio = '-1', keep = 'yes', panscan = 0},
    {name = '16:9 (Widescreen)', ratio = '16:9', keep = 'yes', panscan = 0},
    {name = '21:9 (Ultrawide / Cinema)', ratio = '21:9', keep = 'yes', panscan = 0},
    {name = '16:10', ratio = '16:10', keep = 'yes', panscan = 0},
    {name = '4:3 (Classic)', ratio = '4:3', keep = 'yes', panscan = 0},
    {name = '1:1 (Square)', ratio = '1:1', keep = 'yes', panscan = 0},
    {name = '9:16 (Vertical)', ratio = '9:16', keep = 'yes', panscan = 0},
    {name = 'Fill / Crop (No black bars)', ratio = '-1', keep = 'yes', panscan = 1.0},
    {name = 'Stretch to window', ratio = '-1', keep = 'no', panscan = 0},
}
local aspect_index = 1

local function apply_aspect_preset(idx)
    local p = aspect_presets[idx]
    if not p then return end
    aspect_index = idx
    set('keepaspect', p.keep)
    set('video-aspect-override', p.ratio)
    set('panscan', p.panscan)
    notice('Aspect: ' .. p.name)
end

local function cycle_aspect()
    local next_idx = (aspect_index % #aspect_presets) + 1
    apply_aspect_preset(next_idx)
end

local function toggle_panscan()
    local cur = get('panscan', 0) or 0
    if cur >= 0.5 then
        set('panscan', 0)
        set('keepaspect', 'yes')
        aspect_index = 1
        notice('Aspect: Normal fit')
    else
        set('panscan', 1.0)
        set('keepaspect', 'yes')
        set('video-aspect-override', '-1')
        aspect_index = 8
        notice('Aspect: Fill / Crop (no black bars)')
    end
end

local function aspect_menu()
    local entries = {}
    for i, p in ipairs(aspect_presets) do
        local e = item(p.name, 'set-aspect', tostring(i), i == aspect_index and '✓' or nil)
        e.active = (i == aspect_index)
        entries[#entries + 1] = e
    end
    menu('aspect', 'Display aspect ratio', entries)
end

local function find_sub_id_by_path(target_path)
    for _, tr in ipairs(tracks()) do
        if tr.type == 'sub' and tr['external-filename'] == target_path then
            return tr.id
        end
    end
    return nil
end

local function launch_browser_sync_studio(initial_tab)
    if not get('path') then notice('Open a video first'); return end
    local a, b = selected('sid'), selected('secondary-sid')
    if sync_studio_timer then sync_studio_timer:kill(); sync_studio_timer = nil end
    if sync_studio_proc then mp.abort_async_command(sync_studio_proc); sync_studio_proc = nil end
    if sync_studio_file then os.remove(sync_studio_file); sync_studio_file = nil end

    local tab = initial_tab or ((not a and not b) and 'generate' or 'sync')
    notice(tab == 'generate' and 'Opening Translate & Generate Studio…' or 'Opening wide Sync Studio in browser…')
    local gen = clip_generation
    local path = get('path')

    local function start_server(primary_lines, secondary_lines)
        if gen ~= clip_generation then return end
        local token = tostring(math.floor(mp.get_time() * 1000)) .. '-' .. tostring(math.random(10000, 99999))
        sync_studio_file = '/tmp/mpv-sync-' .. token .. '.json'
        sync_studio_seq = 0
        local payload = {
            primary = primary_lines or {},
            secondary = secondary_lines or {},
            primary_name = a and track_label(a) or 'Primary (none)',
            secondary_name = b and track_label(b) or 'Secondary (none)',
            primary_delay = get('sub-delay', 0),
            secondary_delay = get('secondary-sub-delay', 0),
            time_pos = get('time-pos', 0),
            video_path = path,
            initial_tab = tab,
            cmd_file = sync_studio_file,
        }
        local cmd_file = sync_studio_file
        sync_studio_timer = mp.add_periodic_timer(0.15, function()
            local f = io.open(cmd_file, 'r')
            if not f then return end
            local raw = f:read('*a')
            f:close()
            local cmd = utils.parse_json(raw)
            if type(cmd) ~= 'table' or (cmd.seq or 0) <= sync_studio_seq then return end
            sync_studio_seq = cmd.seq
            if type(cmd.primary_delay) == 'number' then set('sub-delay', cmd.primary_delay) end
            if type(cmd.secondary_delay) == 'number' then set('secondary-sub-delay', cmd.secondary_delay) end
            if type(cmd.seek) == 'number' then seek(cmd.seek) end
            if cmd.toggle_pause then mp.commandv('cycle', 'pause') end
            if type(cmd.add_sub) == 'string' and cmd.add_sub ~= '' then
                local sub_path = cmd.add_sub
                local role = cmd.role or 'primary'
                if role == 'secondary' then
                    mp.commandv('sub-add', sub_path, 'auto')
                    mp.add_timeout(0.25, function()
                        local id = find_sub_id_by_path(sub_path)
                        if id then
                            set('secondary-sid', id)
                            secondary_visible = true
                            update_secondary()
                        end
                    end)
                else
                    mp.commandv('sub-add', sub_path, 'select')
                end
                local fname = sub_path:match('([^/]+)$') or sub_path
                notice('Loaded subtitle: ' .. fname)
            end
            if cmd.close then
                if sync_studio_timer then sync_studio_timer:kill(); sync_studio_timer = nil end
                os.remove(cmd_file)
                sync_studio_file = nil
            end
        end)
        sync_studio_proc = helper('sync-studio', payload, function()
            sync_studio_proc = nil
            if sync_studio_timer then sync_studio_timer:kill(); sync_studio_timer = nil end
            if cmd_file then os.remove(cmd_file) end
            if sync_studio_file == cmd_file then sync_studio_file = nil end
        end)
    end

    if not a and not b then
        start_server({}, {})
        return
    end
    subtitle_line(path, false, function(primary_lines)
        if gen ~= clip_generation then return end
        subtitle_line(path, true, function(secondary_lines)
            if gen ~= clip_generation then return end
            start_server(primary_lines or {}, secondary_lines or {})
        end)
    end)
end

local function find_paired_line(lines, delay, ref_start, ref_end)
    if not lines or #lines == 0 then return nil end
    local best_ov, best_ov_val = nil, 0
    local best_near, best_near_dist = nil, math.huge
    for i, line in ipairs(lines) do
        local s = (line.start or 0) + delay
        local e = (line['end'] or (s + 1.5)) + delay
        local ov = math.min(e, ref_end) - math.max(s, ref_start)
        if ov > best_ov_val then
            best_ov_val = ov
            best_ov = {idx = i, line = line, overlap = true, delta = s - ref_start}
        end
        local dist = math.abs(s - ref_start)
        if dist < best_near_dist then
            best_near_dist = dist
            best_near = {idx = i, line = line, overlap = false, delta = s - ref_start}
        end
    end
    return best_ov or best_near
end

local function fmt_delta_hint(match)
    if not match then return 'no track' end
    local d = match.delta or 0
    if match.overlap and math.abs(d) <= 0.25 then
        return string.format('✓ synced (%+.2fs)', d)
    elseif match.overlap then
        return string.format('≈ %+.2fs (%s)', d, d > 0 and 'late' or 'early')
    else
        return string.format('✗ %+.2fs (%s)', d, d > 0 and 'late' or 'early')
    end
end

local function render_in_app_sync(opening)
    local st = in_app_sync
    if not st then return end
    local d_en = get('sub-delay', 0) or 0
    local d_fa = get('secondary-sub-delay', 0) or 0
    local t_label = st.target == 'both' and 'BOTH' or (st.target == 'secondary' and 'Persian (2nd)' or 'English (1st)')
    local cur_delay = st.target == 'both'
        and string.format('%+.2f / %+.2f s', d_en, d_fa)
        or string.format('%+.3f s', st.target == 'secondary' and d_fa or d_en)

    local function kitem(title, name, arg, hint, extra)
        local e = item(title, name, arg, hint)
        e.keep_open = true
        if extra then for k, v in pairs(extra) do e[k] = v end end
        return e
    end

    local entries = {}
    local anchor_fa = (st.target == 'primary') and (#st.secondary > 0)
    local hdr_label = anchor_fa
        and 'Live preview: when Persian is shown → English is:'
        or 'Live preview: when English is shown → Persian is:'
    entries[#entries + 1] = {title = hdr_label, selectable = false, muted = true, hint = fmt_ms(st.anchor)}

    if anchor_fa then
        -- Anchor on Persian, show live overlapping/nearest English beneath each line
        local fa_slice = slice_near(st.secondary, d_fa, st.anchor, 3)
        for _, row in ipairs(fa_slice) do
            local rs = (row.line.start or 0) + d_fa
            local re_t = (row.line['end'] or (rs + 2)) + d_fa
            local txt = escape_for_input(row.line.text)
            entries[#entries + 1] = kitem(txt, 'sync-ui-pick-fa', row.idx, 'FA · ' .. fmt_ms(rs), {
                active = st.sel_fa == row.idx, align = 'right', bold = true,
            })
            local m = find_paired_line(st.primary, d_en, rs, re_t)
            if m then
                local mtxt = escape_for_input(m.line.text)
                if #mtxt > 58 then mtxt = mtxt:sub(1, 55) .. '…' end
                local prefix = m.overlap and '↳ ' or '↳ (nearest) '
                entries[#entries + 1] = kitem(prefix .. mtxt, 'sync-ui-pick-en', m.idx, fmt_delta_hint(m), {
                    active = st.sel_en == m.idx, muted = not m.overlap,
                })
            else
                entries[#entries + 1] = {title = '↳ (no English subtitle)', selectable = false, muted = true}
            end
        end
    else
        -- Anchor on English, show live overlapping/nearest Persian beneath each line
        local en_slice = slice_near(st.primary, d_en, st.anchor, 3)
        if #en_slice == 0 then
            entries[#entries + 1] = {title = '(No primary text subtitle)', selectable = false, muted = true}
        end
        for _, row in ipairs(en_slice) do
            local rs = (row.line.start or 0) + d_en
            local re_t = (row.line['end'] or (rs + 2)) + d_en
            local txt = escape_for_input(row.line.text)
            if #txt > 58 then txt = txt:sub(1, 55) .. '…' end
            entries[#entries + 1] = kitem(txt, 'sync-ui-pick-en', row.idx, 'EN · ' .. fmt_ms(rs), {
                active = st.sel_en == row.idx, bold = true,
            })
            local m = find_paired_line(st.secondary, d_fa, rs, re_t)
            if m then
                local mtxt = escape_for_input(m.line.text)
                local prefix = m.overlap and '↳ ' or '(نزدیک‌ترین) '
                entries[#entries + 1] = kitem(prefix .. mtxt, 'sync-ui-pick-fa', m.idx, fmt_delta_hint(m), {
                    active = st.sel_fa == m.idx, align = 'right', muted = not m.overlap,
                })
            else
                entries[#entries + 1] = {title = '↳ (no Persian subtitle)', selectable = false, muted = true}
            end
        end
    end

    -- Auto-align buttons when both lines picked
    if st.sel_en and st.sel_fa and st.primary[st.sel_en] and st.secondary[st.sel_fa] then
        local t_en = (st.primary[st.sel_en].start or 0) + d_en
        local t_fa = (st.secondary[st.sel_fa].start or 0) + d_fa
        local diff = t_en - t_fa
        local d_str = string.format('Δ %+.3f s (%+d ms)', diff, math.floor(diff * 1000 + 0.5))
        entries[#entries + 1] = kitem('⚡ Align Persian → English', 'sync-ui-align', 'fa', d_str, {bold = true})
        entries[#entries + 1] = kitem('⚡ Align English → Persian', 'sync-ui-align', 'en', d_str)
    end

    -- Live step controls
    entries[#entries + 1] = {title = '────────────────────────', selectable = false, muted = true}
    entries[#entries + 1] = kitem('Target: ' .. t_label, 'sync-ui-target', nil, cur_delay .. ' · click to switch', {bold = true})
    entries[#entries + 1] = kitem('Earlier  −5.0 s', 'sync-ui-shift', '-5', cur_delay)
    entries[#entries + 1] = kitem('Earlier  −1.0 s', 'sync-ui-shift', '-1', 'Z')
    entries[#entries + 1] = kitem('Earlier  −0.5 s', 'sync-ui-shift', '-0.5', '−500 ms')
    entries[#entries + 1] = kitem('Earlier  −0.1 s', 'sync-ui-shift', '-0.1', '−100 ms')
    entries[#entries + 1] = kitem('Earlier  −0.05 s', 'sync-ui-shift', '-0.05', '−50 ms')
    entries[#entries + 1] = kitem('Later  +0.05 s', 'sync-ui-shift', '0.05', '+50 ms')
    entries[#entries + 1] = kitem('Later  +0.1 s', 'sync-ui-shift', '0.1', '+100 ms')
    entries[#entries + 1] = kitem('Later  +0.5 s', 'sync-ui-shift', '0.5', '+500 ms')
    entries[#entries + 1] = kitem('Later  +1.0 s', 'sync-ui-shift', '1', 'X')
    entries[#entries + 1] = kitem('Later  +5.0 s', 'sync-ui-shift', '5', cur_delay)
    entries[#entries + 1] = kitem('Custom shift (e.g. -250ms or 1.5)…', 'sync-ui-custom', 'shift')
    entries[#entries + 1] = kitem('Set exact delay (e.g. -2 or 500ms)…', 'sync-ui-custom', 'exact')
    entries[#entries + 1] = kitem('Reset ' .. t_label .. ' delay (0.00 s)', 'sync-ui-reset', nil, cur_delay)

    -- Playback & utilities
    entries[#entries + 1] = {title = '────────────────────────', selectable = false, muted = true}
    entries[#entries + 1] = kitem('◀ Preview −10 s', 'sync-ui-pan', '-10', fmt_ms(math.max(0, st.anchor - 10)))
    entries[#entries + 1] = kitem('▶ Preview +10 s', 'sync-ui-pan', '10', fmt_ms(st.anchor + 10))
    entries[#entries + 1] = kitem(get('pause') and '▶ Play video' or '⏸ Pause video', 'sync-ui-pause')
    entries[#entries + 1] = kitem('↻ Jump preview to current time', 'sync-ui-now', nil, fmt_ms(get('time-pos', 0)))
    entries[#entries + 1] = item('Open wide 2-column view in browser…', 'sync-studio')
    entries[#entries + 1] = {
        title = 'Done', value = {'script-message-to', 'uosc', 'close-menu', 'learning-sync-studio'},
    }

    mp.commandv('script-message-to', 'uosc', opening and 'open-menu' or 'update-menu', utils.format_json({
        type = 'learning-sync-studio',
        title = string.format('Sync Studio · EN %+.2fs | FA %+.2fs', d_en, d_fa),
        items = entries,
        search_style = 'disabled',
        on_close = action('sync-ui-closed', st.id),
    }))
end

local in_app_sync_serial = 0
local function open_in_app_sync()
    if not get('path') then notice('Open a video first'); return end
    local a, b = selected('sid'), selected('secondary-sid')
    if not a and not b then notice('No subtitle track loaded'); return end
    local gen = clip_generation
    local path = get('path')
    subtitle_line(path, false, function(primary_lines)
        if gen ~= clip_generation then return end
        subtitle_line(path, true, function(secondary_lines)
            if gen ~= clip_generation then return end
            in_app_sync_serial = in_app_sync_serial + 1
            in_app_sync = {
                id = in_app_sync_serial,
                primary = primary_lines or {},
                secondary = secondary_lines or {},
                anchor = get('time-pos', 0) or 0,
                target = (b and a) and 'secondary' or (b and 'secondary' or 'primary'),
                sel_en = nil,
                sel_fa = nil,
            }
            render_in_app_sync(true)
        end)
    end)
end

local actions = {
    menu = learning_menu, shortcuts = shortcuts_menu, subtitles = subtitle_menu, ['add-subtitles'] = add_files,
    cinema = function() set_mode('Cinema') end, study = function() set_mode('Study') end,
    listening = function() set_mode('Listening') end,
    ['toggle-primary'] = function()
        local visible = not is_primary_visible()
        if reveal_timer and mode == 'Listening' then hide_reveal() end
        set_primary(visible)
    end,
    ['toggle-secondary'] = function() set_secondary(not secondary_visible) end,
    reveal = reveal, ['replay-persian'] = replay_persian,
    ['choose-primary'] = function() track_menu('primary') end,
    ['choose-secondary'] = function() track_menu('secondary') end,
    ['assign-primary'] = function(id) assign('sid', tonumber(id) or 'no'); subtitle_menu() end,
    ['assign-secondary'] = function(id) assign('secondary-sid', tonumber(id) or 'no'); subtitle_menu() end,
    swap = function()
        local a, b = get('sid', 'no'), get('secondary-sid', 'no')
        set('secondary-sid', 'no'); set('sid', b); set('secondary-sid', a)
        subtitle_menu()
    end,
    reload = function(id)
        if not tonumber(id) then return end
        mp.commandv('sub-reload', id)
        track_generation = track_generation + 1
        transcripts = {}
        notice('Subtitle reloaded')
    end,
    ['change-color'] = change_color,
    ['place-subtitle'] = place_subtitle, ['reset-positions'] = reset_positions,
    ['symmetric-positions'] = symmetric_positions,
    ['sync-primary'] = function() sync_menu('primary') end,
    ['sync-secondary'] = function() sync_menu('secondary') end,
    ['sync-both'] = function() sync_menu('both') end,
    ['sync-primary-adjust'] = function(arg) adjustment('primary', arg) end,
    ['sync-secondary-adjust'] = function(arg) adjustment('secondary', arg) end,
    ['sync-both-adjust'] = function(arg) adjustment('both', arg) end,
    ['sync-prompt-shift'] = function(which) prompt_sync_delay(which or 'primary', false) end,
    ['sync-prompt-exact'] = function(which) prompt_sync_delay(which or 'primary', true) end,
    ['sync-studio'] = launch_browser_sync_studio,
    ['sync-studio-inline'] = open_in_app_sync,
    ['sync-ui-closed'] = function(id)
        if in_app_sync and in_app_sync.id == tonumber(id) then in_app_sync = nil end
    end,
    ['sync-ui-pick-en'] = function(idx)
        if not in_app_sync then return end
        in_app_sync.sel_en = tonumber(idx)
        render_in_app_sync()
    end,
    ['sync-ui-pick-fa'] = function(idx)
        if not in_app_sync then return end
        in_app_sync.sel_fa = tonumber(idx)
        render_in_app_sync()
    end,
    ['sync-ui-align'] = function(which)
        local st = in_app_sync
        if not st or not st.sel_en or not st.sel_fa then return end
        local p = st.primary[st.sel_en]
        local s = st.secondary[st.sel_fa]
        if not p or not s then return end
        if which == 'fa' then
            local t_en = (p.start or 0) + (get('sub-delay', 0) or 0)
            set('secondary-sub-delay', t_en - (s.start or 0))
            delay_notice('secondary')
        else
            local t_fa = (s.start or 0) + (get('secondary-sub-delay', 0) or 0)
            set('sub-delay', t_fa - (p.start or 0))
            delay_notice('primary')
        end
        render_in_app_sync()
    end,
    ['sync-ui-target'] = function()
        if not in_app_sync then return end
        local order = {primary = 'secondary', secondary = 'both', both = 'primary'}
        in_app_sync.target = order[in_app_sync.target] or 'primary'
        render_in_app_sync()
    end,
    ['sync-ui-shift'] = function(arg)
        if not in_app_sync then return end
        local v = tonumber(arg)
        if v then shift_delay(in_app_sync.target, v, false) end
        render_in_app_sync()
    end,
    ['sync-ui-reset'] = function()
        if not in_app_sync then return end
        shift_delay(in_app_sync.target, 0, true)
        render_in_app_sync()
    end,
    ['sync-ui-custom'] = function(mode)
        if not in_app_sync then return end
        local target = in_app_sync.target
        local exact = mode == 'exact'
        local prompt = exact
            and ('Set exact ' .. target .. ' delay (e.g. -2, 0.5, 250ms)')
            or ('Shift ' .. target .. ' delay (e.g. -250ms, 1.5, -3)')
        input.get({prompt = prompt, submit = function(text)
            local v = parse_seconds_or_ms(text)
            if not v then notice('Enter a number like -250ms or 1.5'); return end
            shift_delay(target, v, exact)
            render_in_app_sync()
        end})
    end,
    ['sync-ui-pause'] = function()
        mp.commandv('cycle', 'pause')
        mp.add_timeout(0.05, function() render_in_app_sync() end)
    end,
    ['sync-ui-now'] = function()
        if not in_app_sync then return end
        in_app_sync.anchor = get('time-pos', 0) or 0
        render_in_app_sync()
    end,
    ['sync-ui-pan'] = function(arg)
        if not in_app_sync then return end
        in_app_sync.anchor = math.max(0, (in_app_sync.anchor or 0) + (tonumber(arg) or 0))
        render_in_app_sync()
    end,
    ['sub-generate'] = function() launch_browser_sync_studio('generate') end,
    ['aspect-menu'] = aspect_menu,
    ['cycle-aspect'] = cycle_aspect,
    ['toggle-panscan'] = toggle_panscan,
    ['set-aspect'] = function(arg) local i = tonumber(arg); if i then apply_aspect_preset(i) end end,
    ['delay-primary'] = function(arg) local v = tonumber(arg); if v then shift_delay('primary', v, false) end end,
    ['delay-primary-reset'] = function() shift_delay('primary', 0, true) end,
    ['delay-secondary'] = function(arg) local v = tonumber(arg); if v then shift_delay('secondary', v, false) end end,
    previous = function() move_dialogue(-1) end, next = function() move_dialogue(1) end,
    replay = function() start_segment(latest(), 1) end, ['replay-previous'] = replay_previous,
    ['repeat-count'] = function()
        local line = latest()
        if not line then notice('No dialogue available'); return end
        input.get({prompt = 'Total playbacks (1–20)', default_text = tostring(opts.repeats), submit = function(text)
            local count = tonumber(text)
            if count and count % 1 == 0 and count >= 1 and count <= 20 then start_segment(line, count)
            else notice('Enter a whole number from 1 to 20') end
        end})
    end,
    ['auto-pause'] = function()
        autopause = not autopause
        last_pause = nil
        if autopause then work_timer:resume() end
        status()
        notice('Dialogue auto-pause ' .. bool_label(autopause):lower())
    end,
    loop = function()
        if segment and not segment.remaining then
            clear_segment(); status(); notice('Dialogue loop off')
        else start_segment(latest()) end
    end,
    ab = function() clear_segment(); mp.commandv('ab-loop'); status() end,
    transcript = function() show_transcript(false) end,
    ['transcript-secondary'] = function() show_transcript(true) end,
    ['seek-line'] = function(pos) if tonumber(pos) then clear_segment(); seek(tonumber(pos) + 0.015); status() end end,
    copy = function() copy(false) end, ['copy-secondary'] = function() copy(true) end,
    dictionary = dictionary, ['dictionary-input'] = function() submit_dictionary() end,
    ['lookup-term'] = submit_dictionary, translate = open_translation,
    ['dialogue-open'] = open_dialogue_panel, ['dialogue-closed'] = close_dialogue_panel,
    ['dialogue-audio'] = play_panel_audio, ['dialogue-word'] = lookup_panel_word,
    ['dialogue-back'] = function()
        if not dialogue_panel then return end
        dialogue_panel.word, dialogue_panel.definition = nil, nil
        render_dialogue_panel()
    end,
    ['dialogue-translate'] = translate_panel_line,
    ['dialogue-ai'] = explain_panel_ai,
    ['dialogue-ai-copy'] = copy_panel_ai,
    ['ai-explain-current'] = ai_explain_current,
    ['ai-settings'] = ai_settings_menu,
    ['ai-set-key'] = function()
        input.get({prompt = 'API key (leave blank for localhost/Ollama)', submit = function(text)
            local key = escape_for_input(text)
            if key == '' then return end
            helper('ai-config-set', {apiKey = key}, function(ok)
                notice(ok and 'API key saved' or 'Could not save API key')
            end)
        end})
    end,
    ['ai-clear-key'] = function()
        helper('ai-config-set', {clearApiKey = true}, function(ok)
            notice(ok and 'API key cleared' or 'Could not clear API key')
        end)
    end,
    ['ai-set-url'] = function(current)
        input.get({prompt = 'AI Base URL (e.g. https://api.openai.com/v1 or http://localhost:11434/v1)', default_text = current or '', submit = function(text)
            local url = escape_for_input(text)
            if url == '' then return end
            helper('ai-config-set', {baseUrl = url}, function(ok)
                notice(ok and 'Base URL saved' or 'Could not save Base URL')
            end)
        end})
    end,
    ['ai-set-model-custom'] = function(current)
        input.get({prompt = 'AI model name', default_text = current or '', submit = function(text)
            local m = escape_for_input(text)
            if m == '' then return end
            helper('ai-config-set', {model = m}, function(ok)
                if ok then notice('AI model: ' .. m) end
            end)
        end})
    end,
    ['ai-effort-menu'] = function(current)
        local entries = {}
        for _, lvl in ipairs({'', 'none', 'minimal', 'low', 'medium', 'high'}) do
            local label = lvl == '' and 'default (omit)' or lvl
            local e = item(label, 'ai-set-effort', lvl)
            e.active = lvl == (current or '')
            entries[#entries + 1] = e
        end
        menu('ai-effort', 'Reasoning effort (optional)', entries)
    end,
    ['ai-set-effort'] = function(lvl)
        helper('ai-config-set', {reasoningEffort = lvl}, function(ok)
            if ok then notice('Reasoning effort: ' .. lvl) end
        end)
    end,
    ['ai-clear-cache'] = function()
        helper('ai-cache-clear', {}, function(ok)
            notice(ok and 'AI cache cleared' or 'Could not clear AI cache')
        end)
    end,
    ['dialogue-translate-browser'] = function()
        if dialogue_panel then open_google_translation(escape_for_input(dialogue_panel.line.text)) end
    end,
    save = function() record_line('save') end, ['save-note'] = function() note_prompt('save') end,
    anki = function() record_line('card') end, ['anki-note'] = function() note_prompt('card') end,
    ['open-data'] = function()
        helper('folder', nil, function(ok) if not ok then notice('Could not open the data folder') end end)
    end,
}
for name, callback in pairs(actions) do
    mp.register_script_message('do-' .. name, callback)
    bind(name, callback)
end
mp.register_script_message('resolve-resume', resolve_resume)
mp.add_hook('on_loaded', 50, prepare_resume)
mp.add_hook('on_unload', 50, finish_resume)
mp.observe_property('pause', 'bool', function(_, paused)
    local held_for_dialogue = dialogue_panel and not dialogue_panel.preview
    if paused == false and (held_for_dialogue or (resume_session and resume_session.choice)) then
        set('pause', true)
    end
end)

mp.register_event('start-file', function()
    stop_placement()
    clip_generation = clip_generation + 1
    last_dialogue, track_signature = nil, nil
    transcripts = {}
    if refresh_tracks then refresh_tracks:kill(); refresh_tracks = nil end
    if dialog_request then mp.abort_async_command(dialog_request) end
    if sync_studio_timer then sync_studio_timer:kill(); sync_studio_timer = nil end
    if sync_studio_proc then mp.abort_async_command(sync_studio_proc); sync_studio_proc = nil end
    if sync_studio_file then os.remove(sync_studio_file); sync_studio_file = nil end
    set_mode('Cinema', true)
    set('ab-loop-a', 'no'); set('ab-loop-b', 'no')
    set('sub-delay', 0); set('secondary-sub-delay', 0)
end)

mp.register_event('file-loaded', function()
    choose_defaults(true)
    update_primary()
    status()
    show_resume_choice()
end)

mp.observe_property('track-list', 'native', function()
    local signature = subtitle_signature()
    if track_signature == signature then return end
    track_signature = signature
    if refresh_tracks then refresh_tracks:kill() end
    refresh_tracks = mp.add_timeout(0.2, function()
        refresh_tracks = nil
        choose_defaults(false)
    end)
end)

for _, name in ipairs({'secondary-sub-text', 'secondary-sid', 'secondary-sub-pos', 'secondary-sub-scale',
    'secondary-sub-delay', 'sub-font-size', 'osd-dimensions'}) do
    mp.observe_property(name, 'native', update_secondary)
end
for _, name in ipairs({'sub-text', 'sid', 'sub-pos', 'sub-scale', 'sub-color', 'sub-font',
    'sub-font-size', 'sub-border-size', 'sub-shadow-offset', 'osd-dimensions'}) do
    mp.observe_property(name, 'native', update_primary)
end
mp.observe_property('sub-start', 'native', remember_dialogue)
mp.observe_property('secondary-sub-text', 'native', remember_dialogue)
mp.set_key_bindings({{'MBTN_LEFT', open_dialogue_panel}}, subtitle_click_section, 'force')
for _, name in ipairs({'sub-text', 'sid', 'sub-pos', 'sub-scale', 'sub-font-size', 'sub-margin-y',
    'sub-margin-y-offset', 'sub-visibility', 'osd-dimensions', 'user-data/uosc/menu/type',
    'window-dragging'}) do
    mp.observe_property(name, 'native', update_subtitle_click_area)
end
mp.register_event('end-file', function()
    if in_app_sync then
        in_app_sync = nil
        mp.commandv('script-message-to', 'uosc', 'close-menu', 'learning-sync-studio')
    end
    if dialogue_panel then
        close_dialogue_panel(dialogue_panel.id, true)
        mp.commandv('script-message-to', 'uosc', 'close-menu', dialogue_menu_type)
    end
    stop_placement()
    primary_overlay:remove()
    secondary_overlay:remove()
end)
mp.register_event('shutdown', function()
    if sync_studio_timer then sync_studio_timer:kill(); sync_studio_timer = nil end
    if sync_studio_proc then mp.abort_async_command(sync_studio_proc); sync_studio_proc = nil end
    if sync_studio_file then os.remove(sync_studio_file); sync_studio_file = nil end
end)
load_appearance()
mp.add_timeout(0.1, status)
