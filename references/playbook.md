# Playbook：手工命令、清单说明与排错

本文件是 `SKILL.md` 的补充，给需要手动执行、核对或排查的人看。所有命令都在 **管理员** 或 **普通用户** PowerShell 中按需运行；不熟的命令先只读看输出。

## 0. 环境检查（只读）

```powershell
$PSVersionTable.PSVersion                 # Windows PowerShell 5.1 或 PowerShell 7（pwsh）均可；装了 pwsh 优先用它
[Security.Principal.WindowsIdentity]::GetCurrent().Name
([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Get-PSDrive -PSProvider FileSystem | Select-Object Name, @{n='FreeGB';e={[math]::Round($_.Free/1GB,1)}}, @{n='UsedGB';e={[math]::Round($_.Used/1GB,1)}}
```

## 1. 诊断脚本到底测了什么

- 每个固定盘的总量/可用量；系统盘（`$env:SystemDrive`）。
- 已知文件夹（Documents、Downloads、Pictures、Videos、Music、Desktop）的实际路径、大小、文件数、是否为 junction。
- 清理清单（`common.ps1` 的 `$script:WdcCleanCatalog`）里存在的目录的大小与文件数。
- AppData `Local`、`Roaming` 下 ≥200MB 的候选（跳过重解析点）。
- 卸载注册表（HKLM/HKCU、32/64 位）中 `InstallLocation` 在系统盘、非系统目录、≥100MB 的程序候选（按路径去嵌套，避免父目录+子产品重复计算）。
- 目标盘根目录下的"空文件夹"（可枚举且不含任何文件）。
- `profile.json` 里记录的本机迁移。

输出：`diagnosis.md`（中文）与 `diagnosis.json`。诊断不会修改任何东西，也不会自动清理。

## 2. 清理清单（`common.ps1` → `WdcCleanCatalog`）

| id | 内容 | 需管理员 | 默认 | 说明 |
|---|---|---|---|---|
| `windows_old` | `C:\Windows.old` | 是 | 是 | 升级旧系统残留；删除后无法回滚旧版 Windows |
| `windows_bt` / `windows_ws` | `$WINDOWS.~BT` / `$WINDOWS.~WS` | 是 | 否 | 升级安装暂存 |
| `temp_user` | `%TEMP%` 内容 | 否 | 是 | 保留文件夹；被占用跳过 |
| `temp_windows` | `C:\Windows\Temp` 内容 | 是 | 是 | 同上 |
| `update_download` | `C:\Windows\SoftwareDistribution\Download` 内容 | 是 | 是 | Windows 会按需重新下载 |
| `delivery_optimization` | `...\DeliveryOptimization` 内容 | 是 | 是 | 传递优化缓存 |
| `nvidia_dxcache` | `%LOCALAPPDATA%\NVIDIA\DXCache` 内容 | 否 | 是 | 自动重建；少量 `.nvph` 被驱动占用 |
| `nvidia_glcache` | `...\NVIDIA\GLCache` 内容 | 否 | 是 | 自动重建 |
| `crash_dumps` | `%LOCALAPPDATA%\CrashDumps` 内容 | 否 | 是 | 调试用崩溃转储 |
| `thumbcache` | `%LOCALAPPDATA%\Microsoft\Windows\Explorer\thumbcache_*.db` | 否 | 否 | 资源管理器自动重建 |
| `recycle_bin` | 当前用户回收站 | 否 | 否 | 永久删除，不可恢复 |
| 空文件夹 | 目标盘根目录下的纯空目录 | 视位置 | 是 | 仅可枚举且无文件；执行时再复核 |

**不删**：`System Volume Information`、`$RECYCLE.BIN`、页面文件、休眠文件、系统还原点、Windows 目录中清单之外的内容、任何用户文档内容。

## 3. 迁移做了什么（`actions.ps1` → `Invoke-WdcMigrateDir`）

1. 检查目标：必须与源不同卷、目标不存在或为空；否则该动作在计划里 `available=false`。
2. `robocopy <源> <目标> /E /MOVE /XJ /R:1 /W:1 ...`（`/XJ` 跳过 junction，`/MOVE` 移动文件后清理源）。
3. 源剩余目录用 `cmd /c rd` 删除；失败（文件被占用）→ `failed/partial`，不会硬删。
4. `cmd /c mklink /J "<源>" "<目标>"` 建目录联接（junction）。
5. 已知文件夹：同时写 `HKCU\...\User Shell Folders`、`Shell Folders` 并调用 `SHSetKnownFolderPath`；`Documents` 内原有的 `My Music/My Pictures/My Videos` junction 会保留并指向用户目录。
6. 程序本体：`icacls <目标> /inheritance:e` 等让 ACL 可用；需管理员。
7. 成功后把 `{id, source, target, kind, ...}` 写进 `profile.json` 的 `migrations`，供 `undo.ps1` 使用。

手工等价命令（以迁移「下载」为例，**先退出占用程序**）：

```powershell
$src = "$env:USERPROFILE\Downloads"; $dst = 'D:\Downloads'
robocopy $src $dst /E /MOVE /XJ /R:1 /W:1
if ($LASTEXITCODE -le 7) { cmd /c rd "$src" ; cmd /c mklink /J "$src" "$dst" }
```

## 4. 手工核对

```powershell
# 磁盘可用空间
Get-PSDrive C,D | Select-Object Name, @{n='FreeGB';e={[math]::Round($_.Free/1GB,2)}}
# junction 是否生效
cmd /c dir /AL "$env:USERPROFILE" | findstr /i "JUNCTION"
# 已知文件夹实际位置
Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders' | Select-Object Personal, '{374DE290-123F-4565-9164-39C4925E467B}'
# 存储感知
Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\StorageSense\Parameters\StoragePolicy'
```

结果以 `runs\<时间戳>\result.json` 的 `summary` 与各项 `status/message` 为准。

## 5. 排错

### 5.1 隐藏的提权控制台卡住
`Start-Process -Verb RunAs -WindowStyle Hidden` 后，提权进程的窗口看不到也点不了。如果提权脚本里有 `Remove-Item`（不带 `-Confirm:$false`）或 `rd`（不带 `/q`），它会等确认而永远卡住。
- 解决：杀掉该进程（需管理员 `taskkill /F /PID <pid>`），改用非交互命令重写脚本再跑。
- 本 skill 的 `execute.ps1 -ElevatedWorker` 已全部使用非交互参数。

### 5.2 Windows.old 删不干净（拒绝访问）
顺序：`takeown /F C:\Windows.old /R /A /D Y` → `icacls C:\Windows.old /grant *S-1-5-32-544:F /T /C` → `attrib -R -S -H C:\Windows.old /S /D` → `robocopy <空目录> C:\Windows.old /MIR /R:1 /W:1 /MT:8` → `cmd /c rd /s /q C:\Windows.old`。仍不行时重启后再试；不要反复弹 UAC。

### 5.3 文件被占用（partial）
- NVIDIA DXCache 的 `.nvph`、缩略图、TEMP 内文件可能被驱动/资源管理器占用 → 跳过即可，不是失败。
- 外壳扩展 DLL（例如 WPS 在 `%LOCALAPPDATA%\kingsoft\...\*.dll`）可能被 `explorer.exe` 加载；关闭相关程序或重启 explorer（先告知用户）后重试。
- 不要为了删除去结束用户正在用的程序。

### 5.4 中文脚本乱码 / 语法错误
Windows PowerShell 5.1 读无 BOM 的 UTF-8 会按 ANSI 解码。含中文的 `.ps1` 要保存为 **UTF-8 with BOM**：

```powershell
$p = '.\scripts\plan.ps1'
$t = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8)
[IO.File]::WriteAllText($p, $t, (New-Object Text.UTF8Encoding($true)))
```

### 5.5 撤销迁移
`undo.ps1 -RunDir <runs\...> -Ids migrate:folder:Downloads -DryRun` 先看；确认后 `-Yes`。撤销前提：源还是 junction 且指向目标、目标仍在。程序被占用时撤销也可能失败，先退出程序。

### 5.6 目标盘选择
`diagnose.ps1 -TargetDrive D:` / `plan.ps1 -TargetDrive D:`。不指定时自动选空间最大的非系统固定盘。不要选网络盘、可移动盘或光驱。

## 6. 验证清单（发布/修改后自测）

1. `powershell.exe -NoProfile -Command "[System.Management.Automation.Language.Parser]::ParseFile('<script>', [ref]$null, [ref]$errs)"` → 每个脚本 0 错误（用 5.1 解析器）。
2. `diagnose.ps1 -TargetDrive <有空间的盘>` 在干净的临时 `-OutDir` 下跑通，`diagnosis.json` 可解析。
3. `plan.ps1` 生成 `plan.md/plan.json`；`execute.ps1 -DryRun -Select all` 不产生任何改动。
4. 在临时目录自测迁移：源目录含子目录/文件 → `execute.ps1 -Select "migrate:path:0" -Yes`（或直接用 `actions.ps1` 的函数）→ 检查 junction、文件数、`undo.ps1 -Yes` 后源恢复、目标删除。
5. 真实机器上先只读诊断，再按用户勾选执行；结束后 `Get-PSDrive` 核对空间并读 `result.json`。
