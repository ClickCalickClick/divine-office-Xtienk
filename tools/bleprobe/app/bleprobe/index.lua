-- BLE Probe 0.2: a test app, not a product. Measures what the companion link can really do,
-- using the InkApp Bluetooth API (spec section 31). Two tests, each run against a Python script
-- on a Mac (mac/x4probe.py):
--   Server test (recommended design): the X4 advertises a service, the Mac connects like the phone
--     will, sends 50 KB three ways, and asks the X4 to send 10 KB back.
--   Client test: the X4 connects to the Mac's service, writes to it (echoed back), reads the MTU,
--     and receives a size ladder and 50 KB of notifications.
-- The report shows on screen and is saved as report.txt (SD: XTApps/bleprobe/files/report.txt).

local W, H, M = 480, 800, 16

-- Server test: the X4's own service
local S_SVC = '5c3a0001-7f1e-4b6a-9d2e-1b2c3d4e5f60'
local S_RX  = '5c3a0002-7f1e-4b6a-9d2e-1b2c3d4e5f60'   -- the Mac writes here
local S_TX  = '5c3a0003-7f1e-4b6a-9d2e-1b2c3d4e5f60'   -- the X4 notifies here
local S_NAME = 'X4Probe-X4'
-- Client test: the Mac's service (Nordic UART UUIDs)
local C_SVC = '6e400001-b5a3-f393-e0a9-e50e24dcca9e'
local C_RX  = '6e400002-b5a3-f393-e0a9-e50e24dcca9e'   -- the X4 writes here
local C_TX  = '6e400003-b5a3-f393-e0a9-e50e24dcca9e'   -- the Mac notifies here
local C_NAME = 'X4Probe'

local lines, top, view, per_page, follow = {}, 1, {}, 1, true
local status = 'Starting'
local svc, conn = nil, nil
local runs, cur, ladder = {}, nil, {}
local notes, echoes, writes = 0, 0, 0
local BTN_Y, BTN_H = H - 64, 52
local buttons = {
  { label = 'Server test', x = M, w = 216 },
  { label = 'Client test', x = M + 232, w = W - 2 * M - 232 },
}

local function now() local ok, t = pcall(function() return ctx.clock:millis() end); return ok and tonumber(t) or 0 end
local function redraw() pcall(function() ctx:invalidate() end) end
local function short(v, n)
  local s = tostring(v)
  n = n or 60
  if #s > n then s = s:sub(1, n) .. '...' end
  return s
end
local function add(s) lines[#lines + 1] = tostring(s) end
local function save() pcall(function() ctx.storage:write('report.txt', table.concat(lines, '\n') .. '\n') end) end
local function after(ms, fn)
  pcall(function() ctx:after(ms, function()
    local ok, e = pcall(fn)
    if not ok then add('error: ' .. short(e, 120)); save(); redraw() end
  end) end)
end
local function set_status(s) status = s; redraw() end

local function stop_all()
  if svc then pcall(function() svc:close() end); svc = nil end
  if conn then pcall(function() conn:close() end); conn = nil end
end

local function reset(title)
  stop_all()
  lines, runs, ladder, cur, top, follow = {}, {}, {}, nil, 1, true
  notes, echoes, writes = 0, 0, 0
  add('BLE Probe 0.2: ' .. title)
  local api, fw = '?', '?'
  pcall(function() api = tostring(ctx.api.major) .. '.' .. tostring(ctx.api.minor) end)
  pcall(function() fw = tostring(ctx.device.firmware) end)
  add('firmware ' .. fw .. ', api ' .. api .. ', ctx.ble ' .. type(ctx.ble))
end

------------------------------------------------------------------ run accounting

-- a run of data packets 'D<seq 4 digits><filler>' framed by 'B <n> <count> <label>' and 'E <n>'
local function begin_run(data)
  local n, count, label = data:match('^B (%d+) (%d+) ?(.*)$')
  cur = { n = tonumber(n), count = tonumber(count) or 0, label = label or '', t0 = now(),
          got = 0, bytes = 0, maxlen = 0, gaps = 0, last = -1 }
  runs[#runs + 1] = cur
  status = 'Receiving run ' .. tostring(n)
end

local function data_packet(data)
  local r = cur
  if not r then return end
  r.got = r.got + 1
  r.bytes = r.bytes + #data
  if #data > r.maxlen then r.maxlen = #data end
  local seq = tonumber(data:sub(2, 5))
  if seq and seq ~= r.last + 1 then r.gaps = r.gaps + 1 end
  if seq then r.last = seq end
end

local function end_run()
  local r = cur
  if not r then return nil end
  cur = nil
  r.ms = now() - r.t0
  local kbs = r.ms > 0 and (r.bytes / 1024) / (r.ms / 1000) or 0
  add(string.format('Run %d (%s): %d/%d packets, %d bytes, %d ms, %.1f KB/s, largest %d B, %d gaps',
    r.n, r.label, r.got, r.count, r.bytes, r.ms, kbs, r.maxlen, r.gaps))
  save()
  return r
end

------------------------------------------------------------------ server test (X4 serves)

local function uplink(n, size)
  -- send `size` bytes to the Mac as notifications of mtu-3 bytes, retrying while the queue is busy
  local chunk = 20
  pcall(function() chunk = math.max(20, svc:mtu() - 3) end)
  local count = (size + chunk - 1) // chunk
  local seq, busy, t0 = 0, 0, now()
  add(string.format('Uplink %d: sending %d bytes as %d notifications of %d B', n, size, count, chunk))
  local function pump()
    if not svc then return end
    local sent = 0
    while seq < count and sent < 6 do
      local head = string.format('D%04d', seq % 10000)
      local ok, err = svc:notify(S_TX, head .. string.rep('.', chunk - #head))
      if not ok then
        if err == 'busy' then busy = busy + 1; break end
        add('  notify stopped: ' .. short(err)); save(); redraw(); return
      end
      seq, sent = seq + 1, sent + 1
    end
    if seq < count then after(15, pump) else
      local ms = now() - t0
      add(string.format('  queued all in %d ms (%d busy waits)', ms, busy))
      local function fin()
        local ok, err = svc:notify(S_TX, string.format('UE %d %d %d', n, count, ms))
        if not ok and err == 'busy' then after(20, fin) end
      end
      fin()
      save(); redraw()
    end
  end
  pump()
end

local function reply(text)
  if not svc then return end
  local ok, err = svc:notify(S_TX, text)
  if not ok and err == 'busy' then after(20, function() reply(text) end) end
end

local function on_server_write(data)
  writes = writes + 1
  local c = data:sub(1, 1)
  if c == 'D' then data_packet(data); return end
  if data:sub(1, 5) == 'HELLO' then
    local mtu = '?'
    pcall(function() mtu = tostring(svc:mtu()) end)
    add('Mac said hello. MTU ' .. mtu .. ' (packets up to ' .. (tonumber(mtu) and (tonumber(mtu) - 3) or '?') .. ' bytes).')
    reply('HI mtu=' .. mtu)
    redraw()
  elseif c == 'B' then begin_run(data)
  elseif c == 'E' then
    local r = end_run()
    if r then reply(string.format('R %d %d %d %d %d', r.n, r.got, r.bytes, r.ms, r.gaps)) end
    redraw()
  elseif c == 'U' then
    local n, size = data:match('^U (%d+) (%d+)')
    uplink(tonumber(n) or 1, tonumber(size) or 10240)
  elseif c == 'Z' then
    add('')
    add(string.format('Done. %d writes received from the Mac.', writes))
    add('RESULT: server mode works. Compare the runs above for speed and lost packets.')
    set_status('Done')
    save()
  else
    add('Mac wrote: ' .. short(data, 50)); redraw()
  end
end

local function server_test()
  reset('server test (the X4 advertises, the Mac connects like the phone will)')
  if not ctx.ble then add('No ctx.ble: check the ble permission.'); set_status('No Bluetooth'); return end
  local s, err = ctx.ble:serve({
    name = S_NAME,
    service = S_SVC,
    chars = {
      { uuid = S_RX, write = true, write_no_response = true },
      { uuid = S_TX, read = true, notify = true },
    },
    advertise = { interval_ms = 100 },
  }, {
    on_connect = function(_c, _s, peer)
      add('Mac connected: ' .. tostring(peer and peer.address) .. ' (' .. tostring(peer and peer.address_type) .. ')')
      set_status('Connected')
    end,
    on_write = function(_c, _s, _uuid, data)
      local ok, e = pcall(on_server_write, type(data) == 'string' and data or tostring(data))
      if not ok then add('write handler error: ' .. short(e, 80)) end
    end,
    on_subscribe = function(_c, _s, uuid, enabled)
      add('Mac ' .. (enabled and 'subscribed to' or 'unsubscribed from') .. ' notifications.')
      redraw()
    end,
    on_disconnect = function(_c, _s, e)
      add('Mac disconnected' .. (e and (': ' .. short(e)) or '') .. '. Advertising again.')
      if status ~= 'Done' then set_status('Advertising') end
      save(); redraw()
    end,
  })
  if not s then add('serve failed: ' .. short(err)); set_status('Serve failed'); save(); return end
  svc = s
  pcall(function() svc:set_value(S_TX, 'X4Probe ready') end)
  add('Advertising as ' .. S_NAME .. '. On the Mac run:  x4probe.py client')
  set_status('Advertising')
  save()
end

------------------------------------------------------------------ client test (X4 connects)

local function on_client_note(data)
  notes = notes + 1
  local c = data:sub(1, 1)
  if data:sub(1, 5) == 'ECHO:' then
    echoes = echoes + 1
    add('  Mac received: ' .. short(data:sub(6), 50))
    redraw()
  elseif c == 'L' then
    local want = tonumber(data:match('^L(%d+):'))
    ladder[#ladder + 1] = string.format('%s->%d', tostring(want), #data)
  elseif c == 'M' then
    add('Packet ladder (sent->received bytes): ' .. table.concat(ladder, '  '))
    save(); redraw()
  elseif c == 'B' then begin_run(data)
  elseif c == 'D' then data_packet(data)
  elseif c == 'E' then end_run(); redraw()
  elseif c == 'Z' then
    add('')
    add(string.format('Done. %d notifications, %d echoes.', notes, echoes))
    add(echoes > 0 and 'RESULT: the X4 can write to the phone side.' or 'RESULT: no write reached the Mac.')
    set_status('Done')
    save()
  end
end

local function client_steps(cn)
  -- one GATT operation at a time: each step starts from the previous callback
  local mtu = 0
  pcall(function() mtu = cn:mtu() end)
  add('Connected. MTU ' .. tostring(mtu) .. '.')
  cn:subscribe(C_TX, true, function(_c, _cn, e)
    if e then add('subscribe failed: ' .. short(e)); set_status('Subscribe failed'); save(); return end
    add('Subscribed. Writing to the Mac:')
    local ok, err = cn:write(C_RX, 'W1 with response, hello from X4', { response = true }, function(_c2, _cn2, e2)
      add('  W1 (with response) callback: ' .. (e2 and short(e2) or 'ok'))
      local ok2, err2 = cn:write(C_RX, 'W2 no response', { response = false }, function(_c3, _cn3, e3)
        add('  W2 (no response) callback: ' .. (e3 and short(e3) or 'ok'))
        local big = 'W3 long ' .. string.rep('x', 400)
        cn:write(C_RX, big, { response = true }, function(_c4, _cn4, e4)
          add('  W3 (408 bytes, with response) callback: ' .. (e4 and short(e4) or 'ok'))
          cn:read(C_TX, function(_c5, _cn5, data, e5)
            add('  read: ' .. (data and string.format('%q', short(data, 30)) or ('error ' .. short(e5))))
            save(); redraw()
          end)
        end)
      end)
      if not ok2 then add('  W2 refused: ' .. short(err2)) end
    end)
    if not ok then add('  W1 refused: ' .. short(err)) end
    set_status('Testing')
  end)
end

local function client_test()
  reset('client test (the X4 connects to the Mac)')
  if not ctx.ble then add('No ctx.ble: check the ble permission.'); set_status('No Bluetooth'); return end
  set_status('Scanning')
  local hit = false
  local s, err = ctx.ble:scan({ duration_ms = 10000, name = C_NAME, limit = 5 }, {
    on_device = function(_c, sc, d)
      if hit or not d then return end
      hit = true
      pcall(function() sc:stop() end)
      add('Found ' .. tostring(d.name) .. ' ' .. tostring(d.address) .. ', rssi ' .. tostring(d.rssi))
      local c, cerr = ctx.ble:connect({ address = d.address, address_type = d.address_type, timeout_ms = 10000 }, {
        on_connect = function(_c2, cn) conn = cn; local ok, e = pcall(client_steps, cn); if not ok then add('error: ' .. short(e, 100)) end end,
        on_notify = function(_c2, _cn, _h, data)
          local ok, e = pcall(on_client_note, type(data) == 'string' and data or tostring(data))
          if not ok then add('notify error: ' .. short(e, 80)) end
        end,
        on_disconnect = function(_c2, _cn, e)
          add('Disconnected' .. (e and (': ' .. short(e)) or '') .. '.')
          conn = nil
          if status ~= 'Done' then set_status('Disconnected') end
          save()
        end,
      })
      if not c then add('connect refused: ' .. short(cerr)); set_status('Connect failed') end
    end,
    on_done = function(_c, _s, _devs, e)
      if hit then return end
      add('X4Probe not found' .. (e and (' (' .. short(e) .. ')') or '') .. '. On the Mac run:  x4probe.py server')
      set_status('Not found'); save()
    end,
  })
  if not s then add('scan refused: ' .. short(err)); set_status('Scan failed') end
end

------------------------------------------------------------------ drawing and input

local function font(name) local ok, f = pcall(function() return ctx.fonts[name] end); return ok and f or nil end
local function lh(f) local ok, h = pcall(function() return f.line_height end); return (ok and tonumber(h)) or 22 end
local function width(f, s)
  local ok, w = pcall(function() return f:measure(s) end)
  return (ok and type(w) == 'number') and w or #s * 9
end

local function wrapped(f)
  local out, maxw = {}, W - 2 * M
  for _, s in ipairs(lines) do
    if s == '' then out[#out + 1] = '' else
      local line = ''
      for word in s:gmatch('%S+') do
        local cand = line == '' and word or (line .. ' ' .. word)
        if line ~= '' and width(f, cand) > maxw then out[#out + 1] = line; line = '  ' .. word else line = cand end
      end
      out[#out + 1] = line
    end
  end
  return out
end

function on_draw(c, g)
  g:clear(0)
  local fm, fs = font('medium'), font('small') or font('medium')
  g:text(M, 14, 'BLE Probe', { font = fm })
  g:text(M + 160, 18, short(status, 30), { font = fs })
  g:rect(0, 52, W, 2, { fill = true })
  view = wrapped(fs)
  local step = lh(fs) + 2
  per_page = (BTN_Y - 66 - 8) // step
  if follow then top = math.max(1, #view - per_page + 1) end   -- show the newest lines until the user scrolls
  if top > #view then top = math.max(1, #view - per_page + 1) end
  for i = 0, per_page - 1 do
    local s = view[top + i]
    if not s then break end
    g:text(M, 62 + i * step, s, { font = fs })
  end
  for _, b in ipairs(buttons) do
    g:rect(b.x, BTN_Y, b.w, BTN_H)
    g:text(b.x + 14, BTN_Y + 14, b.label, { font = fs })
  end
end

local function scroll(d)
  follow = false
  top = math.max(1, math.min(top + d * math.max(1, per_page - 2), math.max(1, #view - per_page + 1)))
  redraw()
end

local KEY_GAP_MS = 250
local last_key, last_ms = nil, nil
local function key_ok(ev)
  local ph = ev.phase or ev.action or ev.state
  if ph == 'up' or ph == 'release' or ph == 'released' or ev.pressed == false then return false end
  local t = tonumber(ev.time_ms)
  if t and last_key == ev.key and last_ms and t - last_ms >= 0 and t - last_ms < KEY_GAP_MS then return false end
  last_key, last_ms = ev.key, t
  return true
end

function on_input(c, ev)
  if ev.type == 'key' and ev.key == 'back' then return false end   -- Back leaves the app
  local ok, err = pcall(function()
    if ev.type == 'key' then
      if not key_ok(ev) then return end
      if ev.key == 'down' or ev.key == 'right' then scroll(1)
      elseif ev.key == 'up' or ev.key == 'left' then scroll(-1) end
      return
    end
    if ev.type ~= 'pointer' then return end
    if ev.phase and ev.phase ~= 'up' then return end
    local x, y, gs = ev.x or 0, ev.y or 0, ev.gesture
    if gs == 'swipe_up' or gs == 'swipe_left' then scroll(1); return end
    if gs == 'swipe_down' or gs == 'swipe_right' then scroll(-1); return end
    if y >= BTN_Y and y < BTN_Y + BTN_H then
      if x < buttons[2].x then server_test() else client_test() end
    elseif y > H / 2 then scroll(1) else scroll(-1) end
  end)
  if not ok then add('input error: ' .. short(err, 80)); redraw() end
  return true
end

function on_load(c) local ok, err = pcall(server_test); if not ok then add('start error: ' .. short(err, 120)); redraw() end end
function on_leave() stop_all(); save() end
