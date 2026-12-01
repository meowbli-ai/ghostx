-- Keep the last Codex thread selected in this Rex block.
--
-- This script is started by the shell wrapper for one foreground Codex
-- invocation.  It is deliberately scoped to that invocation's Rex block.
-- The Perl helper performs the authoritative checks before changing state.

local session_id = os.getenv("REX_SESSION") or ""
local block_id = os.getenv("REX_BLOCK") or ""
local helper = os.getenv("GHOSTX_REX_STATE_HELPER") or ""
if helper == "" then
  local data_home = os.getenv("XDG_DATA_HOME") or ((os.getenv("HOME") or "") .. "/.local/share")
  helper = data_home .. "/ghostx/runtime/libexec/rex-codex-state"
end

if session_id == "" or block_id == "" or helper == "" then
  return
end

local function hex_part(value, length)
  return type(value) == "string"
    and #value == length
    and value:match("^[0-9a-fA-F]+$") ~= nil
end

local function thread_title(value)
  if type(value) ~= "string" then
    return nil
  end

  local suffix = ""
  local prefix = value
  if value:sub(-3) == "..." then
    suffix = "..."
    prefix = value:sub(1, -4)
  elseif value:sub(-1) == "…" then
    suffix = "..."
    prefix = value:sub(1, -2)
  end

  local parts = {}
  for part in prefix:gmatch("[^-]+") do
    parts[#parts + 1] = part
  end
  if #parts ~= 5 or not hex_part(parts[1], 8) or not hex_part(parts[2], 4)
      or not hex_part(parts[3], 4) or not hex_part(parts[4], 4) then
    return nil
  end
  if suffix == "" then
    return hex_part(parts[5], 12) and prefix:lower() or nil
  end
  return hex_part(parts[5], 5) and (prefix:lower() .. "...") or nil
end

local saved = {}

rex.on("terminal.title_changed", function(ctx, event)
  if ctx.session_id ~= session_id or ctx.block_id ~= block_id then
    return
  end

  local owner = event.owner or (event.payload and event.payload.owner)
  if type(owner) ~= "table" or owner.name ~= "codex" then
    return
  end
  local pid = tonumber(owner.pid)
  if not pid or pid < 1 or pid % 1 ~= 0 then
    return
  end

  local candidate = thread_title(event.title or (event.payload and event.payload.title))
  if not candidate then
    return
  end

  local key = candidate .. ":" .. tostring(pid)
  if saved[key] then
    return
  end

  local result = rex.exec({
    "/usr/bin/perl", helper, "observe", session_id, block_id, candidate, tostring(pid),
  })
  if result and result.ok then
    saved[key] = true
  end
end)
