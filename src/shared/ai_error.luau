--!strict
local ai_error = {}

function ai_error.exit(status: number, stderr: string, fallback: string?): string
	local first: string? = nil
	for line in string.gmatch(stderr, "[^\n]+") do
		if not string.find(line, "Still starting", 1, true) and not string.find(line, "logs:", 1, true)
			and not string.find(line, "Warning:", 1, true) then
			first = string.sub(line, 1, 300)
			break
		end
	end
	if not first and type(fallback) == "string" and fallback ~= "" then
		first = string.sub(fallback, 1, 300)
	end
	local reason = first or "没有错误输出"
	local message = "AI 程序退出码 " .. tostring(status) .. "：" .. reason
	if string.match(reason, '^Model ".-" not found') then
		message ..= "。请检查该 AI 程序的模型与 provider 配置；后台进程可能没有终端的环境变量。自定义服务地址请写入 omp 的 models.yml，不要只在 shell 中 export；@角色也需要能解析到可用模型。"
	end
	return message
end

local MONTHS: { [string]: number } = {
	jan = 1, feb = 2, mar = 3, apr = 4, may = 5, jun = 6,
	jul = 7, aug = 8, sep = 9, oct = 10, nov = 11, dec = 12,
}

-- Epoch seconds for an RFC 7231 `Sun, 06 Nov 1994 08:49:37 GMT` date. `os.time`
-- interprets both this and `now` in the same local zone, so their difference is
-- still exact.
local function gmt_time(text: string): number?
	local day, month, year, hour, minute, second = string.match(
		text,
		"(%d%d?)%s+(%a%a%a)%s+(%d%d%d%d)%s+(%d%d):(%d%d):(%d%d)%s*gmt"
	)
	local month_number = month and MONTHS[month]
	local parts = {
		year = tonumber(year), month = month_number, day = tonumber(day),
		hour = tonumber(hour), min = tonumber(minute), sec = tonumber(second),
	}
	if not (parts.year and parts.month and parts.day and parts.hour and parts.min and parts.sec) then
		return nil
	end
	return os.time({
		year = parts.year, month = parts.month, day = parts.day,
		hour = parts.hour, min = parts.min, sec = parts.sec,
	})
end

-- Seconds a provider asked us to wait before retrying, from a numeric
-- `Retry-After` header or a "retry after Ns" sentence, or from an HTTP-date
-- header measured against `now` (epoch seconds). A past date yields nil so the
-- caller falls back to its own backoff.
function ai_error.retry_after(text: string?, now: number?): number?
	local lowered = string.lower(tostring(text or ""))
	local seconds = string.match(lowered, "retry%-after%s*[:=]?%s*(%d+)")
		or string.match(lowered, "retry_after%s*[:=]?%s*(%d+)")
		or string.match(lowered, "retry after%s*(%d+)")
	if seconds then
		local value = tonumber(seconds)
		return if value and value > 0 then value else nil
	end
	local at = gmt_time(lowered)
	if not at then
		return nil
	end
	local delay = at - (now or os.time())
	return if delay > 0 then delay else nil
end

return ai_error
