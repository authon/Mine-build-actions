module("luci.controller.fwindex", package.seeall)

local http = require "luci.http"
local sys = require "luci.sys"
local fs = require "nixio.fs"

local INDEX_URL = "https://github.com/authon/Mine-build-actions/releases/download/Update-x86/index.json"
local CACHE = "/tmp/fwindex.json"
local TTL = 300
local DL = "/tmp/fwupdate.img.gz"
local LOG = "/tmp/fwupdate.log"

local function sh(cmd)
	local h = io.popen(cmd .. " 2>&1")
	if not h then return "" end
	local r = h:read("*a") or ""
	h:close()
	return r
end

local function proxy()
	local p = sh([[awk -F'=' '/^GITHUB_PROXY=/ {gsub(/"/,"",$2); print $2}' /etc/openwrt_update 2>/dev/null]])
	p = (p or ""):gsub("%s+$", "")
	return p
end

local function fresh(path, ttl)
	local st = fs.stat(path, "mtime")
	return st and (os.time() - st) < ttl
end

local function read_all(path)
	if not fs.access(path) then return nil end
	local f = io.open(path, "r")
	if not f then return nil end
	local t = f:read("*a")
	f:close()
	return t
end

-- 先直连，直连失败才走代理
local function fetch_index()
	if fresh(CACHE, TTL) then return read_all(CACHE) end

	local tmp = CACHE .. ".tmp"
	sh("rm -f " .. tmp)

	-- 1) 直连
	sh(string.format("curl -fsSL --max-time 15 -o %s '%s' 2>/dev/null", tmp, INDEX_URL))
	if fs.access(tmp) and fresh(tmp, 60) then
		sh("mv " .. tmp .. " " .. CACHE)
		return read_all(CACHE)
	end

	-- 2) 直连失败，走代理
	local px = proxy()
	if px ~= "" then
		sh(string.format("curl -fsSL --max-time 20 -o %s '%s/%s' 2>/dev/null", tmp, px, INDEX_URL))
		if fs.access(tmp) and fresh(tmp, 60) then
			sh("mv " .. tmp .. " " .. CACHE)
			return read_all(CACHE)
		end
	end

	-- 3) 都失败，回退到旧缓存（若有）
	return read_all(CACHE)
end

local function installed_kernel()
	local r = sh("uname -r")
	return (r or ""):gsub("%s+$", "")
end

local function dl_status()
	local pct, speed, done, size = 0, "", false, ""
	if fs.access(LOG) then
		local f = io.open(LOG, "r")
		if f then
			local txt = f:read("*a") or ""
			f:close()
			local p = txt:match("(%d+)%%")
			if p then pct = tonumber(p) end
			local s = txt:match("%%[^%d]-([%d%.]+[KMG]?B?/s)")
			if s then speed = s end
			done = txt:match("saved") ~= nil or txt:match("100%%") ~= nil
		end
	end
	if fs.access(DL) then
		local st = fs.stat(DL)
		if st then size = tostring(st.size) end
	end
	if not fs.access(LOG) then done = false end
	return { percent = pct, speed = speed, done = done, size = size }
end

local function clear_dl()
	sh(string.format("rm -f %s %s %s.tmp", DL, LOG, DL))
end

function index()
	entry({"admin", "system", "fwindex"}, template("fwindex/index"), _("Firmware Repo"), 90).dependent = false
	entry({"admin", "system", "fwindex", "api"}, call("api")).leaf = true
end

function api()
	http.prepare_content("application/json")
	local action = http.formvalue("action") or "list"

	if action == "list" then
		local t = fetch_index()
		if not t then
			http.write_json({ ok = false, error = "index.json 获取失败（检查网络或代理）", kernel = installed_kernel() })
			return
		end
		http.write_raw(t:sub(1, 1) == "{" and t or '{"ok":false}')
		return
	end

	if action == "start" then
		local url = http.formvalue("url") or ""
		-- 只允许本项目 GitHub 的固件地址，防止被当成任意下载器
		if not url:match("^https://github%.com/authon/Mine%-build%-actions/releases/download/") then
			http.write_json({ ok = false, error = "非法下载地址" })
			return
		end
		clear_dl()
		local px = proxy()
		local real = url
		if px ~= "" then real = px .. "/" .. url end
		sh(string.format("(wget -O %s '%s' > %s 2>&1; echo DONE >> %s) &", DL, real, LOG, LOG))
		http.write_json({ ok = true })
		return
	end

	if action == "status" then
		http.write_json(dl_status())
		return
	end

	if action == "flash" then
		local keep = http.formvalue("keep")
		if not fs.access(DL) then
			http.write_json({ ok = false, error = "没有已下载的固件" })
			return
		end
		local args = "-F"
		if keep ~= "1" then args = args .. " -n" end
		sh(string.format("(sleep 1; sysupgrade %s %s > /tmp/fwupdate_flash.log 2>&1) &", args, DL))
		http.write_json({ ok = true })
		return
	end

	http.write_json({ ok = false, error = "unknown action" })
end
