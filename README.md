# TraceCountryBar

一个最小的 macOS 状态栏应用。

点击状态栏图标后，会读取下面几个地址，并在菜单里同时显示走代理和直连时看到的地区结果：

- `https://chatgpt.com/cdn-cgi/trace`
- `https://claude.ai/cdn-cgi/trace`
- `https://www.cloudflare.com/cdn-cgi/trace`
- `https://ipinfo.io/`
- `http://myip.ipip.net`
- `https://www.cip.cc/`

其中：

- Cloudflare trace 使用返回里的 `loc`
- `ipinfo.io` 使用返回里的 `country`
- `myip.ipip.net` 使用页面里的 `来自于：` 后面的地址
- `cip.cc` 使用返回里的 `地址`

状态栏会显示：

- 第一行：`chatgpt` 和 `claude` 的代理地区
- 第二行：强制代理查询到的国家代码，以及 `cip.cc` 识别出的中国访问地区

如果 `chatgpt.com` 走代理返回的地区不是 `US`，状态栏文字会变红。

应用默认使用代理配置：

- `Proxy` 模式会优先读取登录 shell 里的 `ALL_PROXY`、`HTTPS_PROXY`、`HTTP_PROXY`
- 这意味着它会尽量和你在终端里直接跑 `curl` 的代理行为保持一致
- 如果登录 shell 里没有这些变量，则退回当前应用进程环境
- 菜单会直接显示当前生效的代理地址
- 菜单表格会用 `Proxy` 和 `Direct` 两列对比结果
- `Direct` 会调用 `curl --noproxy '*'` 并清空代理相关环境变量，只影响这个应用自身请求，不会修改系统代理，不会关闭你的代理软件
- 每 5 分钟自动刷新一次，打开菜单或点击 `Refresh Now` 也会触发刷新

## Build

```bash
cd /Users/redcreen/Project/TraceCountryBar
./scripts/build_app.sh
```

构建产物：

```text
dist/TraceCountryBar.app
```

## Run

```bash
open /Users/redcreen/Project/TraceCountryBar/dist/TraceCountryBar.app
```
