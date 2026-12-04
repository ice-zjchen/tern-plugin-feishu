local json = { null = newproxy() }
local array_mt = {}

function json.array(values)
	return setmetatable(values or {}, array_mt)
end

function json.is_array(values)
	return type(values) == "table" and getmetatable(values) == array_mt
end

local escapes = { ['"'] = '\\"', ['\\'] = '\\\\', ['\b'] = '\\b', ['\f'] = '\\f', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }
local function quote(value)
	return '"' .. string.gsub(value, '[%z\1-\31\\"]', function(char)
		return escapes[char] or string.format('\\u%04x', string.byte(char))
	end) .. '"'
end

local function encode(value, chunks)
	local kind = type(value)
	if value == json.null or value == nil then
		table.insert(chunks, "null")
	elseif kind == "boolean" then
		table.insert(chunks, tostring(value))
	elseif kind == "number" then
		assert(value == value and math.abs(value) < math.huge, "Non-finite JSON number")
		table.insert(chunks, tostring(value))
	elseif kind == "string" then
		table.insert(chunks, quote(value))
	elseif kind == "table" then
		local length, count, keys = #value, 0, {}
		local list = true
		for key in value do
			count += 1
			if type(key) ~= "number" or key % 1 ~= 0 or key < 1 or key > length then list = false end
			table.insert(keys, key)
		end
		if list and count == length and (length > 0 or json.is_array(value)) then
			table.insert(chunks, "[")
			for i = 1, length do
				if i > 1 then table.insert(chunks, ",") end
				encode(value[i], chunks)
			end
			table.insert(chunks, "]")
		else
			for _, key in keys do assert(type(key) == "string", "Non-string JSON object key") end
			table.sort(keys)
			table.insert(chunks, "{")
			for i, key in keys do
				if i > 1 then table.insert(chunks, ",") end
				table.insert(chunks, quote(key))
				table.insert(chunks, ":")
				encode(value[key], chunks)
			end
			table.insert(chunks, "}")
		end
	else
		error("Cannot encode JSON value of type " .. kind)
	end
end

function json.encode(value)
	local chunks = {}
	encode(value, chunks)
	return table.concat(chunks)
end

return json
