module("luci.controller.fwindex", package.seeall)

local http = require "luci.http"
local jsonc = require "luci.jsonc"
local fs = require "nixio.fs"
local sys = require "luci.sys"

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

local function trim(s)
	return (s or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

local function proxy()
	return trim(sh([[awk -F'=' '/^GITHUB_PROXY=/ {gsub(/"/,"",$2); print $2}' /etc/openwrt_update 2>/dev/null]]))
end

local function cache_age()
	local st = fs.stat(CACHE, "mtime")
	if not st then return nil end
	return os.time() - st
end

-- 后台刷新缓存（不阻塞页面请求）
local function spawn_refresh()
	local age = cache_age()
	if age and age < TTL then return end
	-- 防止并发刷新
	if fs.access(CACHE .. ".lock") then
		local lk = fs.stat(CACHE .. ".lock", "mtime")
		if lk and (os.time() - lk) < 60 then return end
	end
	os.execute("touch " .. CACHE .. ".lock")
	local px = proxy()
	local direct = string.format(
		"curl -fsSL --max-time 15 -o %s.tmp '%s' 2>/dev/null", CACHE, INDEX_URL)
	local viaproxy = ""
	if px ~= "" then
		viaproxy = string.format(
			" ; [ -s %s.tmp ] || curl -fsSL --max-time 20 -o %s.tmp '%s/%s' 2>/dev/null",
			CACHE, CACHE, px, INDEX_URL)
	end
	os.execute(string.format(
		"( %s%s ; [ -s %s.tmp ] && mv %s.tmp %s ; rm -f %s.lock ) >/dev/null 2>&1 &",
		direct, viaproxy, CACHE, CACHE, CACHE, CACHE))
end

local function load_index()
	if not fs.access(CACHE) then return nil end
	local f = io.open(CACHE, "r")
	if not f then return nil end
	local t = f:read("*a")
	f:close()
	if not t or t == "" then return nil end
	local obj = jsonc.parse(t)
	if type(obj) ~= "table" or type(obj.releases) ~= "table" then return nil end
	return obj
end

local function dl_status()
	local pct, speed, done = 0, "", false
	if fs.access(LOG) then
		local f = io.open(LOG, "r")
		if f then
			local txt = f:read("*a") or ""
			f:close()
			for p in txt:gmatch("(%d+)%%") do pct = tonumber(p) end
			local s = txt:match("%%[^%d]-([%d%.]+[KMG]?B?/s)")
			if s then speed = s end
			done = txt:match("DONE") ~= nil
		end
	end
	local size = 0
	local st = fs.access(DL) and fs.stat(DL)
	if st then size = st.size or 0 end
	local cur = ""
	local mf = io.open("/tmp/fwupdate.meta", "r")
	if mf then cur = (mf:read("*a") or ""):gsub("%s+$", "") mf:close() end
	if not fs.access(DL) then cur = "" end
	return { percent = pct, speed = speed, done = done, size = size, current = cur }
end

function index()
	entry({"admin", "system", "fwindex"}, template("fwindex/index"), "固件仓库", 91).dependent = false
	entry({"admin", "system", "fwindex", "api"}, call("api")).leaf = true
end

function api()
	local action = http.formvalue("action") or "list"

	if action == "list" then
		spawn_refresh()
		local obj = load_index()
		local out = {
			ok = obj ~= nil,
			kernel = trim(sys.exec("uname -r")),
			age = cache_age(),
			refreshing = (obj == nil),
			updated = (obj and obj.updated) or "",
		}
		-- 只在确实有数据时才带 releases，避免空表被序列化成 {} 让前端当数组用
		if obj and type(obj.releases) == "table" then
			out.releases = obj.releases
		end
		http.prepare_content("application/json")
		http.write_json(out)
		return
	end

	if action == "refresh" then
		-- 强制刷新：删掉缓存后由前端再取一次（后台下载，不阻塞）
		os.execute("rm -f /tmp/fwindex.json")
		http.prepare_content("application/json")
		http.write_json({ ok = true })
		return
	end

	if action == "start" then
		local url = http.formvalue("url") or ""
		if not url:match("^https://github%.com/authon/Mine%-build%-actions/releases/download/") then
			http.prepare_content("application/json")
			http.write_json({ ok = false, error = "非法下载地址" })
			return
		end
		os.execute(string.format("rm -f %s %s", DL, LOG))
		local mf = io.open("/tmp/fwupdate.meta", "w")
		if mf then mf:write(url) mf:close() end
		local px = proxy()
		-- 先直连；直连下不下来（文件为空）才走代理
		local fallback = ""
		if px ~= "" then
			fallback = string.format(
				" ; [ -s %s ] || wget -O %s '%s/%s' >> %s 2>&1",
				DL, DL, px, url, LOG)
		end
		os.execute(string.format(
			"setsid sh -c \"wget -O %s '%s' >> %s 2>&1%s ; echo DONE >> %s\" >/dev/null 2>&1 </dev/null &",
			DL, url, LOG, fallback, LOG))
		http.prepare_content("application/json")
		http.write_json({ ok = true })
		return
	end

	if action == "status" then
		http.prepare_content("application/json")
		http.write_json(dl_status())
		return
	end

	if action == "flash" then
		if not fs.access(DL) then
			http.prepare_content("application/json")
			http.write_json({ ok = false, error = "没有已下载的固件" })
			return
		end
		-- 默认保留配置；取消勾选则用 -n 不保留
		local keep = http.formvalue("keep")
		local args = ""
		if keep ~= "1" then args = " -n" end
		os.execute(string.format(
			"setsid sh -c 'sleep 2; sysupgrade%s %s' >/tmp/fwupdate_flash.log 2>&1 </dev/null &", args, DL))
		http.prepare_content("application/json")
		http.write_json({ ok = true })
		return
	end

	http.prepare_content("application/json")
	http.write_json({ ok = false, error = "unknown action" })
end
