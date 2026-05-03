local has_ngx = type(ngx) == "table"
local http = has_ngx and require("resty.http") or nil
local cjson = require("cjson.safe")
local config_generator = require("resty.nginx.confgen")

local OPENRESTY = "/usr/local/openresty/bin/openresty"

-- Track all instantiated nodes here
local node_registry = {}
local used_ports = {}

math.randomseed(os.time())

local function read_nameservers()
  local nameservers = {}
  local f = io.open("/etc/resolv.conf", "r")
  if f then
    for line in f:lines() do
      local ip = line:match("^%s*nameserver%s+(%d+%.%d+%.%d+%.%d+)")
      if ip then
        table.insert(nameservers, ip)
        if #nameservers >= 10 then break end
      end
    end
    f:close()
  end
  
  if #nameservers == 0 then
    table.insert(nameservers, "8.8.8.8")
  end
  
  return { addresses = nameservers }
end

local function write_file(path, content)
  local f, err = io.open(path, "w")
  if not f then
    return nil, "write_file: could not open " .. path .. ": " .. tostring(err)
  end
  local ok, werr = f:write(content)
  f:close()
  if not ok then
    return nil, "write_file: " .. tostring(werr)
  end
  return true
end

local function make_temp_dir(namespace)
  namespace = namespace or "node"
  local cmd = ("mktemp -d /tmp/%q"):format(namespace .. ".XXXXXX")
  local handle = io.popen(cmd)
  assert(handle, "make_temp_dir: failed to execute mktemp")
  local result = handle:read("*a")
  handle:close()
  return result:gsub("%s+$", "")
end

local function random_port()
  local port
  local attempts = 0
  repeat
    assert(attempts < 1000, "random_port: could not find a free port after 1000 attempts")
    port = math.random(20000, 60000)
    attempts = attempts + 1
  until not used_ports[port]
  used_ports[port] = true
  return port
end

local function is_internal_server(srv)
  if type(srv.server_name) == "table" then
    for _, name in ipairs(srv.server_name) do
      if name == "__internal_nginx_manager" then return true end
    end
  end
  return srv.server_name == "__internal_nginx_manager"
end

local function inject_internal_and_listen_ports(node)
  local http_conf = node.generator.config.http
  if type(http_conf) ~= "table" then
    http_conf = {}
    node.generator.config.http = http_conf
  end

  local servers = http_conf.server
  if type(servers) ~= "table" then
    servers = {}
    http_conf.server = servers
  end

  -- Normalize single object to an array of servers if necessary
  if servers[1] == nil and next(servers) ~= nil then
    servers = { servers }
    http_conf.server = servers
  end

  -- Inject internal server if not already present
  local has_internal = false
  for _, srv in ipairs(servers) do
    if is_internal_server(srv) then
      has_internal = true
      break
    end
  end

  if not has_internal then
    table.insert(servers, {
      listen = { { unix = node.internal_sock } },
      server_name = { "__internal_nginx_manager" },
      location = {
        { path = "/get_shared_dict", content_by_lua_file = package.searchpath("resty.nginx.manager.utils.shdict", package.path) },
        { path = "/ready", default_type = "text/plain", ["return"] = { code = 200, text = "ready" } },
      },
    })
  end

  -- Inject listen ports for non-internal servers
  for _, srv in ipairs(servers) do
    if not is_internal_server(srv) and not srv.listen then
      srv.listen = { { port = node.port } }
    end
  end
end

local M = {}
M.__index = M

function M.new(opts)
  opts = opts or {}
  assert(type(opts) == "table", "new: opts table required")

  local port = opts.port or random_port()

  if opts.port then
    assert(not used_ports[port], "new: port " .. port .. " is already in use by another node")
    used_ports[port] = true
  end

  local prefix = opts.prefix
  if not prefix then
    prefix = make_temp_dir(opts.namespace)
  else
    -- Ensure prefix directory exists so external scripts can drop files into it before start()
    os.execute(("mkdir -p %q"):format(prefix))
  end
  
  local internal_sock = prefix .. "/manager.sock"
  local generator = config_generator.new()

  local default_http = {
    sendfile = true,
    keepalive_timeout = { timeout = "65s" },
    default_type = "application/octet-stream",
  }
  
  if not (opts.config and opts.config.http and opts.config.http.resolver) then
    default_http.resolver = read_nameservers()
  end

  -- Provide global HTTP configurations without the internal server block initially
  generator:add_config({
    daemon = false,
    pid = "logs/nginx.pid",
    worker_processes = 1,
    error_log = { file = "/dev/stdout", level = "warn" },
    events = { worker_connections = 1024 },
    http = default_http,
  })

  if opts.config then
    generator:add_config(opts.config)
  end

  local node = setmetatable({
    port = port,
    prefix = prefix,
    internal_sock = internal_sock,
    running = false,
    generator = generator,
    openresty = opts.openresty or OPENRESTY,
    supress_stdout = opts.supress_stdout == true,
    capture_stdout = opts.capture_stdout == true,
    clean_on_stop  = opts.clean_on_stop == true,
  }, M)

  table.insert(node_registry, node)
  
  if newproxy then
    local proxy = newproxy(true)
    getmetatable(proxy).__gc = function()
      if node.running then node:stop() end
    end
    node._gc_proxy = proxy
  end

  return node
end

function M.destroy_all()
  for _, node in ipairs(node_registry) do
    node:stop()
  end
  node_registry = {}
  used_ports = {}
end

function M:start()
  assert(not self.running, "start() called on an already-running node")

  local ok, err = os.execute(("mkdir -p %q/conf %q/logs"):format(self.prefix, self.prefix))
  assert(ok, "start() could not create prefix dirs: " .. tostring(err))

  inject_internal_and_listen_ports(self)

  local conf = self.generator:render()
  ok, err = write_file(self.prefix .. "/conf/nginx.conf", conf)
  assert(ok, "start() could not write nginx.conf: " .. tostring(err))

  local log_path = self.prefix .. "/logs/stdout.log"

  if self.supress_stdout then
    local cmd = ("exec %q -p %q -c conf/nginx.conf > %q 2>&1"):format(
      self.openresty, self.prefix, log_path)
    local process, perr = io.popen(cmd, "r")
    assert(process, "start() failed to launch openresty: " .. tostring(perr))
    self._process = process

  elseif self.capture_stdout then
    local cmd = ("exec %q -p %q -c conf/nginx.conf"):format(self.openresty, self.prefix)
    local process, perr = io.popen(cmd, "r")
    assert(process, "start() failed to launch openresty: " .. tostring(perr))
    self._process = process

  else
    -- Inherit parent's stdout/stderr so TTY/colors are preserved.
    -- This is BLOCKING: os.execute waits until nginx exits.
    -- We mark the node as running so stop() is a no-op, since nginx already exited.
    local cmd = ("%q -p %q -c conf/nginx.conf"):format(self.openresty, self.prefix)
    self.running = true
    local exit_ok, _, exit_code = os.execute(cmd)
    self.running = false
    self._exit_code = (type(exit_code) == "number") and exit_code or (exit_ok and 0 or 1)
    return  -- skip the pid-readiness wait; nginx is already gone
  end

  -- Only reached for the popen branches
  local ready = false
  if self.generator.config.master_process == false then
    ready = true
  else
    local pid_path = self.prefix .. "/logs/nginx.pid"
    for _ = 1, 50 do
      local f = io.open(pid_path, "r")
      if f then
        local pid = tonumber(f:read("*l"))
        f:close()
        if pid then ready = true; break end
      end
      os.execute("sleep 0.1")
    end
  end
  assert(ready, "start() timed out waiting for Nginx to initialize (no pid file found)")

  self.running = true
end

function M:stop()
  if not self.running then
    -- It may have already exited organically, but we still ensure cleanup fires
    if self.clean_on_stop then
      os.execute(("rm -rf %q"):format(self.prefix))
    end
    return
  end

  local pid
  local pid_path = self.prefix .. "/logs/nginx.pid"
  local f = io.open(pid_path, "r")
  if f then
    pid = tonumber(f:read("*l"))
    f:close()
  end

  if pid then
    os.execute("kill -QUIT " .. pid .. " 2>/dev/null")
    os.execute("pkill -KILL -P " .. pid .. " 2>/dev/null") 
    os.execute("sleep 0.1")
    os.execute("kill -KILL " .. pid .. " 2>/dev/null")
  else
    os.execute(("pkill -KILL -f %q 2>/dev/null"):format(self.prefix))
  end

  if self._process then
    self._process:close()
    self._process = nil
  end

  used_ports[self.port] = nil
  self.running = false
  
  if self.clean_on_stop then
    os.execute(("rm -rf %q"):format(self.prefix))
  end
end

function M:restart()
  self:stop()
  self:start()
end

function M:reload()
  assert(self.running, "reload() called on a node that is not running")
  local ok, err = os.execute(("%q -p %q -s reload"):format(self.openresty, self.prefix))
  assert(ok, "reload() failed: " .. tostring(err))
end

-- ============================================================================
-- Internal / Management API
-- ============================================================================

local function do_internal_request(node, method, path)
  assert(http, "HTTP client unavailable. Please run the script using the 'resty' CLI instead of 'luajit'.")
  local c = http.new()
  c:set_timeout(2000)

  local ok, err = c:connect("unix:" .. node.internal_sock)
  if not ok then
    return nil, "failed to connect to unix socket: " .. tostring(err)
  end

  local res, req_err = c:request({
    method = method,
    path = path,
    headers = { ["Host"] = "localhost" },
  })

  c:set_keepalive()
  return res, req_err
end

function M:wait_ready(timeout)
  timeout = timeout or 5
  local start_time = os.time()

  while os.time() - start_time < timeout do
    local res = do_internal_request(self, "GET", "/ready")
    if res and res.status == 200 then
      return true
    end
    os.execute("sleep 0.1")
  end
  
  return false, "timeout waiting for node to be ready"
end

function M:get_shared_dict(dict_name)
  local res, err = do_internal_request(self, "GET", "/get_shared_dict?dict=" .. dict_name)
  if not res then return nil, err end
  
  local decoded = cjson.decode(res.body)
  if res.status ~= 200 then
    local err_msg = (decoded and decoded.error) or res.body
    return nil, "failed to get shared dict: HTTP " .. res.status .. " - " .. tostring(err_msg)
  end
  
  if not decoded then
    return nil, "failed to decode json body"
  end

  return decoded
end

local function do_request(self, method, path, opts)
  assert(http, "HTTP client unavailable. Please run the script using the 'resty' CLI instead of 'luajit'.")
  local c = http.new()
  c:set_timeout(2000)
  local url = ("http://127.0.0.1:%d%s"):format(self.port, path)

  local merged = {}
  if opts then
    for k, v in pairs(opts) do merged[k] = v end
  end
  merged.method = method

  if type(merged.body) == "table" then
    local json_body, json_err = cjson.encode(merged.body)
    if not json_body then
      return nil, "failed to serialize json body: " .. tostring(json_err)
    end
    merged.body = json_body

    local headers = {}
    if merged.headers then
      for k, v in pairs(merged.headers) do headers[k] = v end
    end
    merged.headers = headers

    local has_ct = false
    for k in pairs(merged.headers) do
      if k:lower() == "content-type" then
        has_ct = true
        break
      end
    end
    if not has_ct then
      merged.headers["Content-Type"] = "application/json"
    end
  end

  local res, err = c:request_uri(url, merged)
  if not res then return nil, err end

  if type(res.body) == "string" then
    local decoded = cjson.decode(res.body)
    if decoded ~= nil then
      res.body = decoded
    end
  end

  return res, err
end

for _, method in ipairs({ "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD" }) do
  local lower_method = method:lower()
  
  -- Synchronous invocation
  M[lower_method] = function(self, path, opts)
    return do_request(self, method, path, opts)
  end
  
  -- Asynchronous invocation returning a promise function
  M[lower_method .. "_async"] = function(self, path, opts)
    local t = ngx.thread.spawn(function()
      return do_request(self, method, path, opts)
    end)
    
    return function()
      local ok, res, err = ngx.thread.wait(t)
      if not ok then
        return nil, res 
      end
      return res, err
    end
  end
end

return M