# Binance Alpha Watch（云端版）

币安 Alpha 空投 / 新币 / 公告监控，跑在 GitHub Actions 上，不需要开电脑。
每 5 分钟扫一次，发现新内容通过 PushPlus 推送到微信（可配多个微信的 token）。

## 目录

| 文件 | 说明 |
|---|---|
| `.github/workflows/alpha-watch.yml` | 定时任务（每 5 分钟 + 手动触发） |
| `alpha_watch.ps1` | 监控与推送脚本 |
| `alpha_config.json` | 轮询参数（token 不写这里，放 GitHub Secrets） |
| `alpha_seen.json` / `alpha_tokens.json` / `alpha_airdrops.json` | 已推送过的条目，避免重复推送；每次运行后自动提交回仓库 |
| `alpha_hits.csv` | 命中记录 |

## 一次性配置步骤

1. 在 GitHub 新建 **Public** 仓库，例如 `binance-alpha-watch`（公开仓库的 Actions 免费且不限时长）。
2. 把本目录里的文件全部上传到仓库根目录（保持 `.github/workflows/alpha-watch.yml` 的路径不变）。
   - 如果 `.github` 文件夹传不上去：在仓库页点 **Add file → Create new file**，文件名填 `.github/workflows/alpha-watch.yml`，把内容粘贴进去即可。
3. 仓库 **Settings → Secrets and variables → Actions → New repository secret**
   - Name: `PUSHPLUS_TOKENS`
   - Value: 多个 token 用英文逗号分隔，例如 `token1,token2`
4. **Actions** 页 → 左侧 **Binance Alpha Watch** → 若提示启用就点启用 → **Run workflow**
   - `test_push` 勾选 true 可只发一条测试消息，验证每个微信都能收到。
   - 之后每 5 分钟自动运行，也会在 Actions 页留下运行记录。

## 说明

- `alpha_hits.csv` 与三个状态 JSON 由 `github-actions[bot]` 自动提交，不要手动改。
- 推送标题固定为 `Binance Alpha`；内容来自币安公告 API、币安 Alpha 代币列表、alpha123.uk 空投数据。
- 想加/换微信：用那个微信关注「pushplus推送加」拿 token，改 `PUSHPLUS_TOKENS` 这个 Secret 即可。
