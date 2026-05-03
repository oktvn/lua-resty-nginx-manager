# lua-resty-nginx-manager

Programmatically spawn, control, and inspect OpenResty/Nginx instances from Openresty. Each node is a fully isolated child process with its own prefix, port, and configuration.

Useful for integration testing, embedded HTTP services, dynamic upstream orchestration, and more.

## Features

- **Declarative Nginx configuration** via Lua tables (powered by [`lua-resty-nginx-confgen`](https://github.com/oktvn/lua-resty-nginx-confgen))
- **Process lifecycle management** - `start`, `stop`, `restart`, `reload`
- **Shared dictionary inspection** - read any `lua_shared_dict` contents at runtime
- **Built-in HTTP methods** - synchronous and asynchronous request methods (`get`, `post`, `put`, `patch`, `delete`, `head`)
- **Automatic port allocation** with collision detection
- **Automatic cleanup** via GC hooks and a global `destroy_all()` for tests
- **Readiness probing** through `wait_ready()`

## Installation

```sh
luarocks install --dev lua-resty-nginx-manager
```

## Quick start

```lua
local manager = require("resty.nginx.manager")

local node = manager.new({
  config = {
    http = {
      server = {
        location = {
          { 
            path = "/hello",
            modifier = "=",
            default_type = "text/plain",
            ["return"] = { code = 200, text = "world" } 
          },
        },
      },
    },
  },
})

node:start()
node:wait_ready()

local res = node:get("/hello")
print(res.status, res.body) -- 200  world

node:stop()
```

You must run the above in an Openresty context, or via [`resty-cli`](https://github.com/openresty/resty-cli).

## API

### `manager.new(opts)`

Creates a new node. Does **not** start it.

| Option           | Type     | Description                                                       |
|------------------|----------|-------------------------------------------------------------------|
| `config`         | table    | **Required.** Declarative Nginx config (merged with internals).   |
| `port`           | number   | Optional. Random port between 20000–60000 if omitted.             |
| `prefix`         | string   | Optional. Working directory. Defaults to `/tmp/node_<port>_<ts>`. |
| `openresty`      | string   | Optional. Path to the OpenResty binary.                           |
| `supress_stdout` | boolean  | Optional. Redirect stdout/stderr to a log file inside the prefix. |

### Lifecycle

| Method        | Description                                           |
|---------------|-------------------------------------------------------|
| `node:start()`   | Render config, write it to disk, spawn OpenResty.    |
| `node:stop()`    | Graceful QUIT, then SIGKILL workers and master.      |
| `node:restart()` | Stop and start.                                       |
| `node:reload()`  | Send `-s reload` to the running master.               |
| `node:wait_ready(timeout)` | Poll `/ready` on the internal socket.       |

### HTTP client

Each node exposes synchronous and asynchronous request methods bound to its own port:

```lua
local res, err = node:post("/api", {
  body = { hello = "world" },          -- requests and responses are auto-serialized to JSON
  headers = { ["X-Trace"] = "abc" },
})

-- Async variant returns a promise to be awaited
local await = node:get_async("/slow")
local res, err = await()
```

JSON response bodies are automatically decoded when the response can be parsed.

Available methods: `get`, `post`, `put`, `patch`, `delete`, `head` - each with an `_async` counterpart.

### Introspection

```lua
local contents, err = node:get_shared_dict("my_cache")
-- => { key1 = { value = ..., flags = ..., ttl = ... }, ... }
```

### Cleanup

```lua
manager.destroy_all()  -- stops every node created in this process
```

Nodes also self-stop when garbage-collected, so leaked references in tests won't leave zombie Nginx processes.

## How it works

When you instantiate a node, the manager injects an internal `server` block that listens on a Unix socket inside the node's prefix. This socket exposes `/ready` and `/get_shared_dict` and is used solely by the manager - your own server blocks remain untouched. If your server blocks omit a `listen` directive, the assigned port is injected automatically.

The OpenResty process is spawned in the foreground via `io.popen` with `daemon off`, so its lifetime is bound to the parent Lua process. Shutdown sends `SIGQUIT` for graceful drain, then `SIGKILL` to workers and master to guarantee teardown.

## License

MIT - see [LICENSE](./LICENSE).