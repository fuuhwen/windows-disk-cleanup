---
name: windows-disk-cleanup
description: "当用户想清理 Windows 10/11 的 C 盘、腾出系统盘空间、把文档/下载/聊天记录/应用数据/程序本体迁到其他盘，或开启存储感知时使用。只读诊断 → 中文计划 → 一次多选确认 → 一次 UAC 执行，迁移可撤销；适用于任意 Win10/11 机器，不绑定特定电脑。"
---

# Windows 磁盘清理与迁移（windows-disk-cleanup）

面向 Windows 10 / 11 的通用 C 盘清理与迁移 skill。**先只读诊断，再给中文计划，用户确认一次，一次 UAC 跑完，最后逐项核对。**
默认档（B）：用户只做一次多选确认，管理员操作打包成一次 UAC；不逐项追问、不反复提权。只依赖 Windows 自带的 Windows PowerShell 5.1（Win10/11 均内置），不需要 Node、Python、git 或第三方清理工具。机器上装了 PowerShell 7（`pwsh`）时优先用 `pwsh` 运行（更快、UTF-8 更省心）；没装就用系统自带的 5.1，脚本对两者都兼容。

## 适用 / 不适用

适用：
- C 盘空间不足，想安全清理 Windows.old、临时文件、更新缓存、NVIDIA 着色器缓存、崩溃转储等；
- 想把「文档 / 下载」等已知文件夹、微信/QQ 等应用数据、或程序本体迁到 D 盘等其他固定盘（原路径用目录联接 junction 保持可用）；
- 想开启存储感知（Storage Sense）自动清理临时文件；
- 想删目标盘根目录下确认是空的文件夹。

不适用：病毒查杀、注册表清理、卸载软件、磁盘分区/格式化/扩容、硬件故障诊断。本 skill **不会卸载任何软件**，也不动用户文档内容（迁移除外）。

## 快速开始（默认档：一次确认 + 一次 UAC）

```powershell
$S = "<skill目录>\scripts"      # 例如 $env:USERPROFILE\.dsh\skills\windows-disk-cleanup\scripts
$PS = if (Get-Command pwsh -ErrorAction SilentlyContinue) { 'pwsh' } else { 'powershell' }   # 有 PowerShell 7 用 7，否则用 5.1
& $PS -NoProfile -ExecutionPolicy Bypass -File "$S\diagnose.ps1" -TargetDrive D:
& $PS -NoProfile -ExecutionPolicy Bypass -File "$S\plan.ps1" -TargetDrive D:
# 把 plan.md 的摘要用中文告诉用户，等用户一次勾选/确认
& $PS -NoProfile -ExecutionPolicy Bypass -File "$S\execute.ps1" -Yes -Select "default"
```

- 不传 `-TargetDrive` 时，诊断会自动选空间最大的非系统固定盘；之后计划沿用该选择。
- `-Yes` 表示用户已在对话中确认过这份计划；脚本仍会自己弹 UAC。用户还没确认时不要带 `-Yes`，脚本会在控制台问一次 y/N（英文）。
- 也可以不带 `-Select` 直接 `-Yes`，等价于 `default`。
- **执行前先把 `plan.md` 的关键内容用中文列给用户**（推荐项、预计释放空间、需要管理员的项、迁移目标路径、风险），并说明"确认后一次 UAC 跑完"。这是默认档里唯一需要问的一次。

### 选择项 `-Select`

| token | 含义 |
|---|---|
| `default` | plan 里 `default=true` 的项（= 推荐项；迁移只含「文档 / 下载」） |
| `recommended` / `all` / `none` | 所有推荐项 / 所有可用项 / 不选 |
| `module:clean`、`module:migrate`、`module:settings` | 该模块所有可用项（含 `default=false` 的，例如程序本体） |
| `<action id>` | 按 id 精确勾选，id 写在 `plan.md` / `plan.json` 里，例如 `clean:temp_user,migrate:appdata:3` |

token 用逗号或空格分隔，大小写不敏感。`plan.md` 每项都带 `[x]` / `[ ]` 勾选框、id、大小、目标路径、是否需管理员、风险与说明，照用户勾选结果拼 `-Select` 即可。

### 干跑

`execute.ps1 -DryRun`（可配 `-Select`）：不删不改，只逐项报告"会做什么"，写 `dryrun-result.json`。用户对计划犹豫、或第一次在某台机器上跑时推荐先干跑。

## 三个可独立调用的模块

`plan.ps1 -Modules clean,migrate,settings` 任选其一或几个；`-Select module:<名>` 只跑该模块。

1. **clean 清理**（默认全推荐项）
   - Windows.old（需管理员；删后失去回滚旧版 Windows 的能力，计划里明确标注）、`$WINDOWS.~BT` / `$WINDOWS.~WS`（默认不选）；
   - 用户 TEMP 内容、`Windows\Temp` 内容、Windows Update 下载缓存、传递优化缓存（保留目录本身，被占用的文件跳过）；
   - NVIDIA DXCache / GLCache、CrashDumps、Explorer 缩略图缓存（默认不选）、回收站（默认不选，永久删除）；
   - 目标盘根目录下的空文件夹（仅「可枚举且不含任何文件」的目录；枚举失败的不算）。
2. **migrate 迁移**（默认只含「文档」「下载」）
   - 已知文件夹：Documents、Downloads 默认推荐；Pictures / Videos / Music / Desktop 可选（`default=false`）；
   - AppData `Local` / `Roaming` 下 ≥200MB 的候选目录（如微信、QQ、腾讯会议、飞书、剪映、豆包等，默认不选）；
   - 程序本体：安装目录在系统盘 `Program Files` 等位置且 ≥300MB 的程序（默认不选，需管理员；通过 `icacls` 改 ACL）；
   - 额外路径：`-MigratePaths "D:\某个目录","E:\另一个"`。
   - 迁移做法：`robocopy /E /MOVE /XJ` → 原位置 `mklink /J` → 已知文件夹同时改注册表 `User Shell Folders`/`Shell Folders` 和 `SHSetKnownFolderPath`；原路径继续可用，程序不受影响。目标位置：已知文件夹 `<目标盘>:\<Documents|Downloads|...>`，应用数据 `<目标盘>:\MovedAppData\<Local|Roaming>\<目录名>`，程序 `<目标盘>:\MovedAppData\Programs\<名称>`，额外路径 `<目标盘>:\MovedAppData\Extra\<名称>`。
   - 目标已存在且非空、或位于同一卷时，该动作标 `available=false` 并在计划里写原因。
3. **settings 系统设置**
   - 开启存储感知：`HKCU\Software\Microsoft\Windows\CurrentVersion\StorageSense\Parameters\StoragePolicy` → `01=1, 04=1, 08=1, 16=0, 256=30`（每月、清理临时文件与回收站、不删下载），执行前记录原值，可 `undo.ps1 -UndoStorageSense` 恢复。

## 安全规则（必须遵守）

- **先诊断再动手**：没有 `diagnosis.json` 不生成计划；没有 `plan.json` 不执行。删除类动作只按计划里的明确路径/清单执行，不做"扫描到啥删啥"。
- **默认档只选 `default=true`**。高风险或不可逆项（Windows.old → 失去回滚；回收站 → 永久删除；程序本体 → 需先退出程序、可能被安全软件拦截）必须用户明确勾选或明确说"全选/都清"。
- 用户说"都删/全清"只代表 clean 模块的清单项；不要扩大到卸载软件或删除用户数据。
- 用户自装软件（微信、QQ、飞书、千问、剪映、豆包、WPS…）**只迁移，不卸载，不删数据**，除非用户明确点名。
- 提权脚本必须完全非交互：提权后是隐藏控制台，没人能回答 `Remove-Item` / `rd` 的确认提示，会永久卡住。统一用 `cmd /c rd /s /q`、`robocopy`、`-Confirm:$false`、`-Force`。
- 被占用的文件直接跳过并标 `partial`，不要为了删除去强杀用户进程；确实需要关闭程序/重启 explorer 时先告知用户。
- 不改系统还原、页面文件、休眠文件、`System Volume Information`、`$RECYCLE.BIN`；不碰 Windows 目录里清单之外的内容。
- 已删除的文件不可恢复（默认不进回收站）；迁移可用 `undo.ps1` 撤销。撤销只针对 `result.json` 中 `status=done` 的迁移与存储感知设置。
- 含中文的 `.ps1` 保持 **UTF-8 with BOM**（Windows PowerShell 5.1 会把无 BOM 的 UTF-8 当 ANSI 读，导致语法错误；PowerShell 7 不受影响）；纯 ASCII 脚本无所谓。修改脚本后要重新确认 BOM。

## 流程与脚本参数

所有脚本都在 `scripts\` 下，`-File` 方式调用；状态目录 `%LOCALAPPDATA%\WindowsDiskCleanup`（`runs\<时间戳>\`、`latest.txt`、`profile.json`）。

### 1) diagnose.ps1（只读）
参数：`-OutDir <目录>`（默认新建 `runs\<时间戳>`）、`-TargetDrive D:`、`-SkipAppScan`、`-SkipProgramScan`。
输出：`diagnosis.json`（机器读）+ `diagnosis.md`（中文，给人看）：各盘空间、已知文件夹、可清理目录及大小、AppData 候选、已安装程序候选、目标盘根目录空文件夹、已有迁移。整个诊断通常 1–3 分钟（AppData/程序测量占大头）。
读 `diagnosis.md` 后用中文向用户概述：C 盘现状、最大几项可释放空间、目标盘是否可用。

### 2) plan.ps1（只读，生成计划）
参数：`-DiagnosisPath <diagnosis.json>`（默认取 `latest.txt` 指向的最新诊断）、`-OutDir <目录>`（默认与诊断同目录）、`-TargetDrive D:`、`-Modules clean,migrate,settings`（默认三个）、`-MigratePaths "D:\a","E:\b"`、`-NoAppData`、`-NoPrograms`。
输出：`plan.md`（中文清单，带 `[x]`/`[ ]`、id、大小、目标、风险、说明、推荐合计释放量）+ `plan.json`。
用户想加/减项时，优先用 `-Select` 在 execute 阶段勾选；需要换目标盘或加额外路径时重新跑 plan。

### 3) 一次确认（默认档唯一的问题）
把 `plan.md` 摘要列给用户：推荐项与合计可释放、需要管理员的项、迁移目标路径、被标 `unavailable` 的项及原因。**只问一次**：用默认勾选 / 改勾选 / 取消。用户已说"按默认/照上次"就直接 `-Select default`，不再逐项确认。

### 4) execute.ps1
参数：`-Plan <plan.json>`（默认 `latest.txt` 下的 plan.json）、`-Select <tokens>`、`-DryRun`、`-Yes`。
流程：解析选择 → 打印清单 →（无 `-Yes` 时 y/N 确认）→ 不需要管理员的项本地执行 → 需要管理员的项写入 `elevated-request.json`，`Start-Process powershell.exe -Verb RunAs -WindowStyle Hidden` **一次 UAC** 跑完（提权 worker 固定用系统自带的 5.1，UAC 行为稳定）→ 合并写 `result.json`、`execute.log`，并更新 `profile.json`（targetDrive、lastSelected、lastModules、migrations、history）。
- 退出码 0 = 正常结束（含用户取消）；2 = 参数/文件问题。
- 用户取消 UAC：管理员项标 `failed`（message 说明 UAC 未完成），非管理员项照常完成。如实汇报；最多再试一次并提示用户点"是"，不要反复弹窗。
- 读 `result.json` 的 `summary`（done / partial / failed / skipped、freedBytes、movedBytes）和每项 `message` 核对后再汇报。

### 5) undo.ps1（撤销迁移）
参数：`-RunDir <runs\...>`（默认最新）、`-Ids <id,...>`、`-UndoStorageSense`、`-DryRun`、`-Yes`。
只对 `status=done` 的 folder/appdata/program/path 迁移：校验源是 junction 且指向目标 → 删除源 junction → robocopy 搬回 → 目标空则删除 → 已知文件夹恢复原路径 → 更新 profile。删除类动作不可撤销。

## 记住偏好（更快：A 少问、B 一次 UAC、D 记住本机）

- 每次执行后 `profile.json` 保存目标盘、上次勾选、迁移记录、历史；**本机 profile 只在本机，绝不发布**。
- 下次先读 `profile.json`：沿用目标盘与上次勾选；用户说"照上次/默认"直接用 `-Select default` 或上次的 `lastSelected`，不再问模块选择。
- 不要为了快省掉只读扫描（C 不做）。如果用户明确只要"清垃圾、别扫大目录"，可以加 `-SkipAppScan -SkipProgramScan` 缩短诊断时间。

## 常见坑与排错

- **空目录误判**：普通用户枚举失败的目录（如带 ACL 的隐藏系统目录）不能被当作空目录；诊断只在"能枚举且无任何文件"时列出空目录，执行时再复核一次，失败就跳过并写原因。
- **被占用的文件**：NVIDIA DXCache 的 `.nvph`、缩略图、TEMP 里的文件常被占用 → 跳过并标 `partial`，不是失败。WPS 等外壳扩展 DLL 被 explorer.exe 占用时，可先让用户关闭相关程序；确有必要再重启 explorer（提前告知）。
- **Windows.old 权限顽固**：takeown + icacls 授权后仍可能拒绝访问，用 `robocopy <空目录> C:\Windows.old /MIR /R:1 /W:1` 或 `cmd /c rd /s /q C:\Windows.old` 重试；不要用会弹确认的交互式命令。
- **不要在隐藏的提权控制台里等输入**：看不到也点不了；所有提权命令都必须自带 `-Confirm:$false` / `/q` / `/R:1 /W:1`。
- **路径含空格/中文**：调用脚本用 `-File "$S\xxx.ps1"`，参数用引号；脚本内部对 `-LiteralPath` 使用已加引号。
- **乱码**：脚本 BOM 要保留；控制台输出可能受代码页影响，以 `diagnosis.md` / `plan.md` / `result.json` 为准（UTF-8）。
- **迁移程序本体**（Program Files 下）需要管理员且程序需先退出；失败时保持原状或可 undo，如实汇报。
- **不要迁移动态链接/重解析点**：robocopy `/XJ` 跳过 junction，脚本对源内已有 junction 做保留处理。
- 不要删除页面文件/休眠文件/System Volume Information；本 skill 不提供这类操作。

## 仓库结构

- `SKILL.md`：本文件。
- `README.md`：安装方法、参数表、示例、FAQ、发布到 SkillHub 的说明。
- `references/playbook.md`：手工命令、清单说明、验证与排错。
- `scripts\common.ps1`、`actions.ps1`、`diagnose.ps1`、`plan.ps1`、`execute.ps1`、`undo.ps1`。
- `LICENSE`：MIT。

## 汇报格式（给用户）

1. 结果一句话：释放了 X GB / 迁移了哪些、去了哪。
2. 关键数字：执行前后 C 盘（和目标盘）可用空间；`done / partial / failed` 数量。
3. 需要用户知道的事：跳过了什么、为什么（如"几个 NVIDIA 缓存文件被占用，约 4MB"）；哪些需要管理员或重启；无法确认是否为空（例如无权限枚举）的目录不会被删。
4. 撤销方式（迁移）与"已删除不可恢复"的提醒。
