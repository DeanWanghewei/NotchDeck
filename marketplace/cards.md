# 独立卡片开发与预览

**世界时钟**是随附示例。在“设置 → 插件市场”中安装后，面板会显示北京、东京、伦敦、纽约和洛杉矶的日期、星期和时间。组件设置可以切换秒数，默认每分钟刷新，面板收起后停止刷新。计算使用系统自带的时区数据，可离线运行。

## 选择扩展方式

| 需求 | 工程与发布方式 |
|---|---|
| 组合多个时区的时钟、日期和星期 | 在独立市场仓库创建 `card-v1` 包，使用宿主的排版、设置和计时功能 |
| 增加系统数据源、控件、交互或卡片类型 | 在主仓库开发 [Swift 组件](../docs/module-development.md) 或宿主渲染器，随安装包发布 |
| 调整 GLM 额度接口的请求声明与解析 | 更新 `subscriptions` 的受限适配脚本，见[市场维护说明](README.md) |

## 从空目录到本地预览

两个仓库放在同一父目录下。在 [NotchDeck-Plugins](https://github.com/DeanWanghewei/NotchDeck-Plugins) 根目录运行以下命令。需要 Python 3.9 或更新版本、系统时区数据、Xcode 和 XcodeGen。下文的 `1.2.0` 是演示用宿主版本，发布时请填实际首个支持该卡片的正式版。

```sh
python3 tools/plugin.py new team-clock --name 团队时钟 --min-app 1.2.0
python3 tools/plugin.py build team-clock
../NotchDeck/scripts/preview-card.sh . team-clock
```

| 文件 | 用途 |
|---|---|
| `plugins/team-clock/manifest.json` | 插件名称、用途、作者、版本、最低宿主、源码和文档链接 |
| `packages/team-clock/1.0.0/plugin.json` | 卡片内容，按原始 UTF-8 字节计算 SHA-256 |
| `catalog.json` | 工具从清单生成的索引，提交前运行 `python3 tools/catalog.py --check` |
| `NotchDeck/build/card-previews/team-clock/` | 本地生成的 `card-light.png`、`card-dark.png` 和两张 `settings-*.png` |

预览命令使用无宿主测试，从本地读取清单与包，核对哈希后用实际组件和设置页渲染。可用第三个参数指定图片输出目录。预览不会安装插件、启动主程序或请求公开目录。编辑卡片后先执行 `build`，校验值不一致时预览会中止。

## 卡片格式

参见[完整世界时钟包](packages/world-clock/1.0.0/plugin.json)。一个卡片最多 64 KiB，包含 1 至 12 行。字段固定，不能嵌入脚本、命令、文件路径或网络请求。

```json
{
  "schemaVersion": 1,
  "id": "team-clock",
  "version": "1.0.0",
  "rows": [
    { "label": "上海", "kind": "time", "timeZone": "Asia/Shanghai" },
    { "label": "伦敦", "kind": "dateTime", "timeZone": "Europe/London" }
  ]
}
```

- `id` 使用小写字母、数字或连字符，长度 1 至 64，发布后保持不变。包的 id 和版本必须与目录路径及清单逐字一致。
- `label` 长度为 1 至 32 个 Unicode 标量，不能有首尾空白、控制字符或换行。`timeZone` 使用 `UTC` 或系统支持的 IANA 区域名。
- `kind` 可用 `time`、`date`、`weekday` 或 `dateTime`。时间行同时给出当地日期和中文星期，日期时间行展示完整日期与时间。
- 宿主按插件 id 分别保存位置、启停与秒数偏好。更新会替换卡片内容，保持原有设置和顺序。

## 发布下一版

先生成新版本，再编辑新目录中的 `plugin.json`。`bump` 不修改旧版文件。以下示例需要在新包的 `rows` 中加入东京一行。

```sh
python3 tools/plugin.py bump team-clock 1.1.0 --notes '新增东京时间'
# 编辑 packages/team-clock/1.1.0/plugin.json
python3 tools/plugin.py build team-clock
../NotchDeck/scripts/preview-card.sh . team-clock
python3 -m unittest discover -s tests -v
python3 tools/catalog.py --check --base "$(git rev-parse origin/main)"
```

提交新目录、清单、生成的索引和文档。独立仓库 CI 对照主应用正式版检查格式支持、最低版本和已发布路径。正式版 v1.1.3 及之前的宿主没有卡片能力。本仓库开发版的随附示例可离线测试，公开发布前必须将 `minimumAppVersion` 对齐首个含 `packageFormats: ["card-v1"]` 的正式版。相同 id 与版本须沿用相同包字节。

合并后，用户在“插件市场 → 更新”中看到新版本和更新说明。用户可在详情页回退一次。已发布包需要修正时，保留原始文件，用更高版本发布修订。
