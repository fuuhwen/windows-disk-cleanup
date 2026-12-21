# windows-disk-cleanup

一个给 Windows 10 / 11 用的 **Agent Skill**：安全地清理 C 盘、把文档 / 下载 / 应用数据 / 程序本体迁到其他盘、开启存储感知。
先只读诊断 → 生成中文计划 → 用户一次多选确认 → 一次 UAC 跑完 → 逐项核对；迁移可撤销。

> 这是给会读 `SKILL.md` 的 AI agent（DSH、Claude Code 等）用的技能包，不是双击运行的 exe。
> 也可以直接照 `SKILL.md` / `references/playbook.md` 里的命令手动跑脚本。

## 特点

- **通用**：只依赖 Win10/11 自带的 Windows PowerShell 5.1；装了 PowerShell 7（`pwsh`）时优先用 pwsh（更快、UTF-8 更省心），两者都兼容。不绑定某一台电脑、不绑定某个盘符（默认自动挑最大的非系统固定盘，可 `-TargetDrive D:` 指定）。
- **默认档 B**：只问一次（多选确认），管理员操作合并成**一次 UAC**；不逐项追问。
- **三个可独立调用的模块**：`clean` 清理、`migrate` 迁移、`settings` 系统设置。
- **只读优先**：诊断和计划都不改任何东西；支持 `-DryRun` 干跑。
- **可撤销**：迁移用 junction 保持原路径可用，`undo.ps1` 可搬回；存储感知可恢复原设置。删除类操作不可恢复。
- **记住本机偏好**：`%LOCALAPPDATA%\WindowsDiskCleanup\profile.json` 保存上次目标盘、勾选项、迁移记录（只在本机，不入库）。
- **不做的事**：不卸载软件、不删用户文档内容、不碰注册表清理、不动系统还原 / 页面文件 / 休眠文件。

## 安装

把整个 `windows-disk-cleanup` 文件夹放进你的 agent 的 skills 目录：

| Agent | 目录 |
|---|---|
| DeepSeek Harness (DSH) | `%USERPROFILE%\.dsh\skills\windows-disk-cleanup\` |
| Claude Code | `%USERPROFILE%\.claude\skills\windows-disk-cleanup\` |

或者直接 `git clone` 到上述目录。目录里必须有 `SKILL.md`、`scripts\`。

## 快速开始（在 PowerShell 里手动跑）

```powershell
$S = "$env:USERPROFILE\.dsh\skills\windows-disk-cleanup\scripts"
$PS = if (Get-Command pwsh -ErrorAction SilentlyContinue) { 'pwsh' } else { 'powershell' }   # 有 PowerShell 7 用 7，否则用 5.1

# 1) 只读诊断（约 1–3 分钟；不加 -TargetDrive 会自动挑盘）
& $PS -NoProfile -ExecutionPolicy Bypass -File "$S\diagnose.ps1" -TargetDrive D:

# 2) 生成中文计划（看 plan.md 里的 [x]/[ ]、大小、目标、风险）
& $PS -NoProfile -ExecutionPolicy Bypass -File "$S\plan.ps1" -TargetDrive D:

# 3) 干跑（可选，什么都不改）
& $PS -NoProfile -ExecutionPolicy Bypass -File "$S\execute.ps1" -DryRun

# 4) 执行（默认勾选；会弹一次 UAC）
& $PS -NoProfile -ExecutionPolicy Bypass -File "$S\execute.ps1" -Yes

# 只清理：-Select "module:clean"
# 只迁移文档和下载：-Select "migrate:folder:Documents,migrate:folder:Downloads"
# 只开启存储感知：-Select "module:settings"

# 5) 撤销迁移（默认最新一次运行；可加 -DryRun 先看）
& $PS -NoProfile -ExecutionPolicy Bypass -File "$S\undo.ps1" -Yes
& $PS -NoProfile -ExecutionPolicy Bypass -File "$S\undo.ps1" -UndoStorageSense -Yes
```

通过 agent 使用时不用记这些：直接说"帮我清一下 C 盘 / 把微信迁到 D 盘 / 把程序也搬过去"即可，agent 按 `SKILL.md` 走流程。

## 三个模块

| 模块 | 默认勾选 | 内容 |
|---|---|---|
| `clean` 清理 | 推荐项 | Windows.old（需管理员，删后失去回滚旧版能力）、`$WINDOWS.~BT`/`~WS`（不推荐）、用户 TEMP、Windows\Temp、Windows Update 下载缓存、传递优化缓存、NVIDIA DXCache/GLCache、CrashDumps、缩略图缓存（可选）、回收站（可选，不可恢复）、目标盘根目录空文件夹 |
| `migrate` 迁移 | 仅「文档」「下载」 | 已知文件夹（Documents/Downloads 推荐；Pictures/Videos/Music/Desktop 可选）、AppData Local/Roaming ≥200MB 候选、程序本体（≥300MB，需管理员）、`-MigratePaths` 额外路径 |
| `settings` 系统设置 | 存储感知 | 开启 Storage Sense：每月、清理临时文件与回收站、不删下载（记录原值，可撤销） |

迁移目标位置：已知文件夹 `<目标盘>:\<Documents|Downloads|...>`；应用数据 `<目标盘>:\MovedAppData\<Local|Roaming>\<目录名>`；程序 `<目标盘>:\MovedAppData\Programs\<名称>`；额外路径 `<目标盘>:\MovedAppData\Extra\<名称>`。
迁移方式：`robocopy /E /MOVE /XJ` → 原位置 `mklink /J`（junction）→ 已知文件夹同时更新注册表与 `SHSetKnownFolderPath`。原路径继续可用，不用改程序设置。

## 参数速查

**diagnose.ps1**：`-OutDir`、`-TargetDrive D:`、`-SkipAppScan`、`-SkipProgramScan`（只读）

**plan.ps1**：`-DiagnosisPath`、`-OutDir`、`-TargetDrive D:`、`-Modules clean,migrate,settings`、`-MigratePaths "D:\a","E:\b"`、`-NoAppData`、`-NoPrograms`（只读）

**execute.ps1**：`-Plan`、`-Select <tokens>`、`-DryRun`、`-Yes`

**undo.ps1**：`-RunDir`、`-Ids <id,...>`、`-UndoStorageSense`、`-DryRun`、`-Yes`

`-Select` token：`default`（=推荐项）、`recommended`、`all`、`none`、`module:clean|migrate|settings`、或具体 id（如 `clean:temp_user,clean:nvidia_dxcache,migrate:appdata:3`，id 见 `plan.md` / `plan.json`）。逗号或空格分隔，大小写不敏感。

## 文件与状态

- 脚本输出在 `%LOCALAPPDATA%\WindowsDiskCleanup\runs\<时间戳>\`：`diagnosis.json/.md`、`plan.json/.md`、`dryrun-result.json`、`elevated-request.json`、`elevated-result.json`、`result.json`、`undo-result.json`、`execute.log`、`undo.log`。
- `%LOCALAPPDATA%\WindowsDiskCleanup\latest.txt` 指向最新 run；`profile.json` 存本机偏好与迁移记录。
- 这些文件都只在本机，不随仓库发布。

## 安全提示

- 默认只选推荐项。Windows.old（失去回滚）、回收站（永久删除）、程序本体（需退出程序、可能被安全软件拦截）要用户明确勾选。
- 提权脚本全部非交互（`cmd /c rd /s /q`、`robocopy /R:1 /W:1`、`-Confirm:$false`）；隐藏的提权控制台等不到任何键盘输入。
- 删除不进回收站，**不可恢复**；迁移可 `undo.ps1` 撤回。
- 被占用的文件会被跳过并标 `partial`（例如 NVIDIA DXCache 的 `.nvph`、缩略图缓存）；不会强杀进程。
- 目录若无法枚举（权限不足），不会被当作"空文件夹"删除。
- 迁移程序本体：需管理员，脚本会处理 ACL；失败可撤销，如实看 `result.json`。

## 常见问题

**Q：要管理员吗？**
A：清理/迁移/设置里只有部分项需要（Windows.old、Windows\Temp、Update 缓存、Program Files 下的程序）。不需要管理员的部分本地直接跑；需要的一次 UAC 打包。

**Q：会卸载软件吗？**
A：不会。只清理系统缓存和迁移（搬走 + junction），不调用卸载器、不删软件数据（迁移除外）。

**Q：会不会把我某台机器的路径写死？**
A：不会。仓库里没有任何个人路径或档案；本机 profile 只在 `%LOCALAPPDATA%\WindowsDiskCleanup\profile.json`。

**Q：为什么提示乱码/脚本报语法错误？**
A：Windows PowerShell 5.1 需要含中文的 `.ps1` 带 UTF-8 BOM。修改脚本后请保持 BOM（本仓库已带）；PowerShell 7（`pwsh`）不受 BOM 影响。

**Q：可以用 PowerShell 7 吗？**
A：可以，六个脚本在 5.1 和 7 下都测过（解析、计划、干跑）。装了 pwsh 时上面的 `$PS` 会自动选它；提权那一步仍由系统自带的 `powershell.exe` 执行，行为不变。

**Q：能只删某个目标吗？**
A：可以：`plan.ps1 -Modules clean` 后用 `-Select "clean:nvidia_dxcache"` 之类精确 id；或手动看 `plan.md` 的 id。

## 发布到 SkillHub（可选，给想上架的人）

SkillHub 是一个「Agent Skill 注册中心 + CLI」，发布本质上是把带 `SKILL.md` 的目录上传并登录账号：

```bash
npm install -g @astron-team/skillhub      # 需要 Node.js
skillhub login                            # 按提示登录/取 token
skillhub publish ./windows-disk-cleanup --namespace <你的命名空间>
```

- 腾讯版：<https://skillhub.cn/>；讯飞版：<https://skill.xfyun.cn/>（默认 registry）。命令与字段以官网/CLI `--help` 为准。
- 发布前确认仓库里没有本机档案（`profile.json`、`runs\`、日志）和任何账号/令牌。
- 不发布到 SkillHub 也完全可用：放进 skills 目录或 `git clone` 即可。

## 目录结构

```
windows-disk-cleanup/
├─ SKILL.md                  # Agent 读的说明与流程
├─ README.md                 # 本文件
├─ LICENSE                   # MIT
├─ references/playbook.md    # 手工命令、清单说明、验证与排错
└─ scripts/
   ├─ common.ps1             # 共享函数：目录测量、profile、选择解析、清理清单
   ├─ actions.ps1            # 删除 / 迁移 / 存储感知等具体动作
   ├─ diagnose.ps1           # 只读诊断
   ├─ plan.ps1               # 生成 plan.md / plan.json
   ├─ execute.ps1            # 执行（一次 UAC）
   └─ undo.ps1               # 撤销迁移 / 恢复存储感知
```

## 许可证

[MIT](LICENSE)
