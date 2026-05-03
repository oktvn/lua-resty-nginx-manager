local cjson = require("cjson.safe")
local dict_name = ngx.var.arg_dict

if not dict_name then
  ngx.status = 400
  ngx.say(cjson.encode({ error = "missing dict parameter" }))
  return
end

local dict = ngx.shared[dict_name]
if not dict then
  ngx.status = 404
  ngx.say(cjson.encode({ error = "dict '" .. dict_name .. "' not found" }))
  return
end

local keys = dict:get_keys(0)
local res = {}

for _, key in ipairs(keys) do
  local val, flags = dict:get(key)
  if val ~= nil then
    res[key] = {
      value = val,
      flags = flags,
      ttl = dict:ttl(key),
    }
  end
end

ngx.header.content_type = "application/json"
ngx.say(cjson.encode(res))