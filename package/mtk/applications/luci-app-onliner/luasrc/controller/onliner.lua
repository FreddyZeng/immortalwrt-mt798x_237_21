module("luci.controller.onliner", package.seeall)
local nixio = require "nixio"
local sys = require "luci.sys"

function index()
	entry({"admin", "status", "onliner"}, alias("admin", "status", "onliner", "onliner"), _("Online User"))
	entry({"admin", "status", "onliner", "onliner"}, template("onliner/onliner"), _("Online User"), 1)
	entry({"admin", "status", "onliner", "speed"}, template("onliner/display"), _("speed"), 2)
	entry({"admin", "status", "onliner", "setnlbw"}, call("set_nlbw"))
end

function set_nlbw()
	-- The script serializes renewal with owner exit. A file alone cannot
	-- tell us whether a watchdog is still alive.
	if nixio.fs.access("/usr/share/onliner/setnlbw.sh") then
		sys.call("/usr/share/onliner/setnlbw.sh >/dev/null 2>&1 &")
	end
	luci.http.prepare_content("application/json")
	luci.http.write('{}')
end
