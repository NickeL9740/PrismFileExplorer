import Foundation

// MARK: - Visual Git Style & Terminology Preferences

/// Git 可视化界面风格：硬核专业图谱 vs 直白新手（存档/读档）视图
public enum GitVisualStyle: String, Codable, CaseIterable, Sendable {
    case proGraph = "proGraph"
    case simpleSaveLoad = "simpleSaveLoad"

    public var displayName: String {
        switch self {
        case .proGraph: return L("硬核专业版（全量图谱与高级操作）", "Pro Graph (Full DAG & Advanced Ops)")
        case .simpleSaveLoad: return L("直白新手版（直观卡片与引导交互）", "Simple Save/Load (Guided Cards)")
        }
    }

    public var shortLabel: String {
        switch self {
        case .proGraph: return L("硬核专业", "Pro Graph")
        case .simpleSaveLoad: return L("直白新手", "Simple Mode")
        }
    }
}

/// Git 术语显示风格：工程术语 / 中文通俗 / 游戏存档读档隐喻
public enum GitTerminologyMode: String, Codable, CaseIterable, Sendable {
    case engineering = "engineering"
    case plainChinese = "plainChinese"
    case saveLoadMetaphor = "saveLoadMetaphor"

    public var displayName: String {
        switch self {
        case .engineering: return L("工程专业术语（Commit / Branch / Merge）", "Engineering Terms (Commit / Branch / Merge)")
        case .plainChinese: return L("中文通俗术语（提交 / 分支 / 合并）", "Plain Terms (Commit / Branch / Merge)")
        case .saveLoadMetaphor: return L("游戏存档术语（存档 / 读档 / 平行世界）", "Save/Load Metaphor (Save / Load / Timeline)")
        }
    }

    public var shortLabel: String {
        switch self {
        case .engineering: return L("专业术语", "Engineering")
        case .plainChinese: return L("中文通俗", "Plain")
        case .saveLoadMetaphor: return L("存档读档", "Save/Load")
        }
    }
}

/// Git 概念词典：为每个按钮与右键操作提供 3 种术语风格的标签与直白悬浮解释
public enum GitActionKey: String, CaseIterable, Sendable {
    case commit
    case pull
    case push
    case fetch
    case createBranch
    case checkout
    case merge
    case rebase
    case cherryPick
    case stash
    case stashPop
    case revert
    case resetSoft
    case resetHard
    case createTag
    case stageAll
    case discard
    case graphNode
}

public struct GitTermDescriptor: Sendable {
    public let title: String
    public let explanation: String
    public let isSafe: Bool
}

public enum GitGlossary {
    public static func describe(_ key: GitActionKey, mode: GitTerminologyMode) -> GitTermDescriptor {
        switch key {
        case .commit:
            switch mode {
            case .engineering:
                return .init(
                    title: "Commit",
                    explanation: L("将当前改动保存为一条新的本地提交记录（不会自动上传到远端）。安全可追溯。", "Save current changes as a new local commit (does not push to remote). Safe and traceable."),
                    isSafe: true
                )
            case .plainChinese:
                return .init(
                    title: L("提交改动", "Save Changes"),
                    explanation: L("把当前修改打包保存成一个历史版本，以后随时可以查看或回退。", "Snapshot your current edits as a version you can inspect or restore anytime."),
                    isSafe: true
                )
            case .saveLoadMetaphor:
                return .init(
                    title: L("新建存档", "New Save"),
                    explanation: L("把当前所有文件状态存成一个永久存档点，以后随时可以读档回来。", "Create a permanent checkpoint of your files so you can load back anytime."),
                    isSafe: true
                )
            }

        case .pull:
            switch mode {
            case .engineering:
                return .init(
                    title: "Pull",
                    explanation: L("从远端仓库拉取最新提交并快进合并到当前分支（git pull --ff-only）。", "Fetch latest commits from remote and fast-forward merge into the current branch (git pull --ff-only)."),
                    isSafe: true
                )
            case .plainChinese:
                return .init(
                    title: L("拉取更新", "Pull Updates"),
                    explanation: L("把服务器上的最新改动同步下载到本机当前分支。", "Download and apply the latest changes from the server to your local branch."),
                    isSafe: true
                )
            case .saveLoadMetaphor:
                return .init(
                    title: L("同步云存档", "Sync Cloud Save"),
                    explanation: L("把云端最新的进度同步到本地，保证你的本地文件是最新版本。", "Sync the newest cloud checkpoint down so your local files stay up to date."),
                    isSafe: true
                )
            }

        case .push:
            switch mode {
            case .engineering:
                return .init(
                    title: "Push",
                    explanation: L("将本地已提交的历史推送到远端仓库（git push）。", "Upload local committed history to the remote repository (git push)."),
                    isSafe: true
                )
            case .plainChinese:
                return .init(
                    title: L("推送上传", "Push Changes"),
                    explanation: L("把本地保存好的提交记录上传到远端服务器备份或共享。", "Upload your saved local commits to the remote server for backup or sharing."),
                    isSafe: true
                )
            case .saveLoadMetaphor:
                return .init(
                    title: L("上传云存档", "Upload Save"),
                    explanation: L("把本地已经存好的存档点上传到云端保存，换电脑或团队协作都能同步。", "Upload your local checkpoints to the cloud for backup or team sync."),
                    isSafe: true
                )
            }

        case .fetch:
            switch mode {
            case .engineering:
                return .init(
                    title: "Fetch",
                    explanation: L("仅获取远端最新分支与提交信息，不修改本地工作区文件（完全安全）。", "Download latest remote refs and commits without modifying local working files (completely safe)."),
                    isSafe: true
                )
            case .plainChinese:
                return .init(
                    title: L("检查远端", "Check Remote"),
                    explanation: L("只刷新远端有没有新版本，绝对不会改动你本地正在写的文件。", "Check if the server has newer versions without touching your local files."),
                    isSafe: true
                )
            case .saveLoadMetaphor:
                return .init(
                    title: L("侦察云端进度", "Scout Cloud"),
                    explanation: L("只看看云端有没有新存档，不会覆盖你手头正在改的文件。", "Peek at whether newer cloud saves exist without overwriting your current work."),
                    isSafe: true
                )
            }

        case .createBranch:
            switch mode {
            case .engineering:
                return .init(
                    title: "New Branch",
                    explanation: L("从当前或指定节点创建一条独立开发分支，互不干扰。", "Create an independent development branch from the current or selected commit."),
                    isSafe: true
                )
            case .plainChinese:
                return .init(
                    title: L("新建分支", "New Branch"),
                    explanation: L("复制出一条独立的开发线，可以放手尝试新想法而不弄乱主版本。", "Start a separate workspace line to experiment freely without affecting the main version."),
                    isSafe: true
                )
            case .saveLoadMetaphor:
                return .init(
                    title: L("开新平行世界", "New Timeline"),
                    explanation: L("从这里分出一条独立的平行时间线，随便折腾也不会影响主存档。", "Fork a parallel timeline from here so experiments never disturb your main save."),
                    isSafe: true
                )
            }

        case .checkout:
            switch mode {
            case .engineering:
                return .init(
                    title: "Checkout",
                    explanation: L("切换到指定分支或查看指定提交的文件状态。", "Switch to the selected branch or inspect files at the selected commit."),
                    isSafe: true
                )
            case .plainChinese:
                return .init(
                    title: L("切换分支", "Switch Branch"),
                    explanation: L("把工作区文件切换到目标分支对应的版本状态。", "Switch your working folder to match the target branch version."),
                    isSafe: true
                )
            case .saveLoadMetaphor:
                return .init(
                    title: L("切换世界线", "Switch Timeline"),
                    explanation: L("立刻切到另一条平行世界线继续工作，原世界线的存档完好保留。", "Jump to another parallel timeline while keeping your previous timeline intact."),
                    isSafe: true
                )
            }

        case .merge:
            switch mode {
            case .engineering:
                return .init(
                    title: "Merge",
                    explanation: L("将目标分支的历史改动合并进当前分支，保留完整分叉与汇合记录。", "Merge changes from the target branch into the current branch, preserving full history."),
                    isSafe: true
                )
            case .plainChinese:
                return .init(
                    title: L("合并分支", "Merge Branch"),
                    explanation: L("把另一条分支做好的修改整合进当前分支里。", "Combine completed changes from another branch into your current branch."),
                    isSafe: true
                )
            case .saveLoadMetaphor:
                return .init(
                    title: L("合并平行世界", "Merge Timeline"),
                    explanation: L("把另一条平行世界线里的成果融合进当前主世界线。", "Blend progress from another timeline into your active timeline."),
                    isSafe: true
                )
            }

        case .rebase:
            switch mode {
            case .engineering:
                return .init(
                    title: "Rebase",
                    explanation: L("将当前分支的提交按顺序重新嫁接到目标节点之上，使历史更线性（会改写本地提交哈希）。", "Replay current branch commits onto the target commit for linear history (rewrites local commit hashes)."),
                    isSafe: false
                )
            case .plainChinese:
                return .init(
                    title: L("变基整理", "Replay on Top"),
                    explanation: L("把当前分支的改动挪到目标版本之后重新应用，让提交树更整洁。", "Move your branch edits on top of the target version for a cleaner linear history."),
                    isSafe: false
                )
            case .saveLoadMetaphor:
                return .init(
                    title: L("整理时间线", "Tidy Timeline"),
                    explanation: L("把当前世界线的改动搬到目标存档之后重放，让路线变成一条直线（适合未上传的本地存档）。", "Replay your local saves onto the target checkpoint to straighten the timeline."),
                    isSafe: false
                )
            }

        case .cherryPick:
            switch mode {
            case .engineering:
                return .init(
                    title: "Cherry-pick",
                    explanation: L("单独提取某一条提交的改动并应用到当前分支，不合并整条分支。", "Apply changes from a single commit onto the current branch without merging the whole branch."),
                    isSafe: true
                )
            case .plainChinese:
                return .init(
                    title: L("摘取此提交", "Pick This Commit"),
                    explanation: L("只把这一个版本里的修改单独拿过来应用到当前分支。", "Bring over only the edits from this single version into your current branch."),
                    isSafe: true
                )
            case .saveLoadMetaphor:
                return .init(
                    title: L("单独复制此存档改动", "Copy This Save's Diff"),
                    explanation: L("只把这一个存档点做的改动精准搬运到当前世界线，不带走其他改动。", "Transplant just this checkpoint's changes into your current timeline."),
                    isSafe: true
                )
            }

        case .stash:
            switch mode {
            case .engineering:
                return .init(
                    title: "Stash",
                    explanation: L("临时储藏当前未提交的工作区改动，让工作区恢复干净，稍后可随时取出。", "Temporarily shelve uncommitted working changes for a clean tree; restore anytime."),
                    isSafe: true
                )
            case .plainChinese:
                return .init(
                    title: L("暂存草稿", "Save Draft"),
                    explanation: L("先把写到一半不想提交的改动收进抽屉里，工作区立刻变干净，随时能拿回来。", "Tuck half-finished edits into a drawer so your folder is clean, and restore them anytime."),
                    isSafe: true
                )
            case .saveLoadMetaphor:
                return .init(
                    title: L("临时寄存箱", "Quick Locker"),
                    explanation: L("把做到一半的半成品先存进寄存箱，方便先切换世界线或处理别的任务，随时可取回。", "Store work-in-progress items in a locker before switching timelines; retrieve anytime."),
                    isSafe: true
                )
            }

        case .stashPop:
            switch mode {
            case .engineering:
                return .init(
                    title: "Stash Pop",
                    explanation: L("取出最近一次储藏的草稿并恢复到当前工作区。", "Apply the most recent stash back into your working tree and remove it from the stack."),
                    isSafe: true
                )
            case .plainChinese:
                return .init(
                    title: L("恢复草稿", "Restore Draft"),
                    explanation: L("把之前暂存进抽屉的未完成改动重新放回当前目录。", "Bring your previously tucked-away draft edits back into the current folder."),
                    isSafe: true
                )
            case .saveLoadMetaphor:
                return .init(
                    title: L("从寄存箱取回", "Take from Locker"),
                    explanation: L("把之前临时寄存的半成品重新取出放到当前目录继续做。", "Retrieve your stored work-in-progress items back into your active folder."),
                    isSafe: true
                )
            }

        case .revert:
            switch mode {
            case .engineering:
                return .init(
                    title: "Revert",
                    explanation: L("生成一条新的反向提交来抵消选定提交的改动，不会破坏已有历史（安全可撤销）。", "Create a new inverse commit that undoes the selected commit without rewriting history (safest)."),
                    isSafe: true
                )
            case .plainChinese:
                return .init(
                    title: L("安全撤销此次提交", "Safely Undo Commit"),
                    explanation: L("新增一条「抵消改动」的记录来还原这次修改，历史完整保留，最安全。", "Add a new undo record that reverses these edits while keeping full history intact."),
                    isSafe: true
                )
            case .saveLoadMetaphor:
                return .init(
                    title: L("制作反悔补丁", "Undo Patch"),
                    explanation: L("生成一个反向补丁把这次存档的改动还原回去，且不会删掉任何历史记录（最安全）。", "Generate a safe reverse patch for this checkpoint without erasing any history."),
                    isSafe: true
                )
            }

        case .resetSoft:
            switch mode {
            case .engineering:
                return .init(
                    title: "Reset --soft",
                    explanation: L("将当前分支指针回退到此提交，但完整保留所有文件改动在暂存区（不丢代码）。", "Move the branch pointer back to this commit while keeping all file edits staged (no data loss)."),
                    isSafe: true
                )
            case .plainChinese:
                return .init(
                    title: L("软回退到此版本（保留改动）", "Soft Rollback (Keep Edits)"),
                    explanation: L("回到这个版本节点，但你后面改过的文件内容都会安全保留在待提交列表里。", "Step back to this version while keeping all your newer edits safely staged."),
                    isSafe: true
                )
            case .saveLoadMetaphor:
                return .init(
                    title: L("温和读档（保留手头改动）", "Gentle Load (Keep Edits)"),
                    explanation: L("把存档指针退回到这一步，但你后来写的文件内容都会完好保留，不会丢失。", "Rewind the save pointer here while keeping all your newer work intact."),
                    isSafe: true
                )
            }

        case .resetHard:
            switch mode {
            case .engineering:
                return .init(
                    title: "Reset --hard",
                    explanation: L("强制将分支和磁盘文件完全重置到此提交，之后未保存的改动将被永久清空！", "Force-reset both branch and disk files to this commit—all unsaved edits after it will be permanently lost!"),
                    isSafe: false
                )
            case .plainChinese:
                return .init(
                    title: L("强制回退（丢弃后续改动）", "Hard Rollback (Discard Edits)"),
                    explanation: L("危险操作：把磁盘上的文件完全恢复成这个版本的样子，之后未提交的修改会丢失。", "Caution: restores disk files to this exact version and permanently discards later uncommitted edits."),
                    isSafe: false
                )
            case .saveLoadMetaphor:
                return .init(
                    title: L("彻底时光倒流（清空后续进度）", "Full Rewind (Erase Later Work)"),
                    explanation: L("注意：会把文件夹彻底倒带到这个存档点，之后没另存的进度会被清空，请先确认！", "Warning: rewinds the folder completely to this checkpoint and erases unsaved progress after it."),
                    isSafe: false
                )
            }

        case .createTag:
            switch mode {
            case .engineering:
                return .init(
                    title: "Create Tag",
                    explanation: L("为该提交打上不可变版本号标签（如 v1.0.0），方便里程碑追踪。", "Attach an immutable version tag (e.g. v1.0.0) to this commit for milestone tracking."),
                    isSafe: true
                )
            case .plainChinese:
                return .init(
                    title: L("打版本标签", "Add Version Tag"),
                    explanation: L("给这个重要节点贴一个醒目的版本号书签（例如 v1.0），方便日后快速定位。", "Pin a clear version bookmark (e.g. v1.0) on this milestone for quick lookup."),
                    isSafe: true
                )
            case .saveLoadMetaphor:
                return .init(
                    title: L("贴里程碑书签", "Milestone Bookmark"),
                    explanation: L("给这个重要存档贴上金色的通关书签，以后一眼就能找到它。", "Pin a golden milestone bookmark on this save so you can spot it immediately."),
                    isSafe: true
                )
            }

        case .stageAll:
            switch mode {
            case .engineering:
                return .init(
                    title: "Stage",
                    explanation: L("将改动加入暂存区（Index），准备包含在下一次 Commit 中。", "Add changes to the staging area (Index) for the next Commit."),
                    isSafe: true
                )
            case .plainChinese:
                return .init(
                    title: L("加入待提交", "Include in Save"),
                    explanation: L("勾选这个文件，表示下次提交时要把它打包进去。", "Mark this file to be included in your next saved version."),
                    isSafe: true
                )
            case .saveLoadMetaphor:
                return .init(
                    title: L("放入存档袋", "Add to Save Bag"),
                    explanation: L("勾选此文件，表示下次点击「新建存档」时会把它一起存进去。", "Check this file to pack it into your next Save checkpoint."),
                    isSafe: true
                )
            }

        case .discard:
            switch mode {
            case .engineering:
                return .init(
                    title: "Discard Changes",
                    explanation: L("放弃该文件尚未提交的本地修改，恢复到上次提交状态（无法撤销）。", "Discard uncommitted local edits in this file and restore the last committed state (cannot be undone)."),
                    isSafe: false
                )
            case .plainChinese:
                return .init(
                    title: L("放弃修改", "Discard Edits"),
                    explanation: L("撤销这个文件还没提交的改动，恢复成上次提交时的样子（不可撤销）。", "Revert unsaved changes in this file back to the previous saved version (irreversible)."),
                    isSafe: false
                )
            case .saveLoadMetaphor:
                return .init(
                    title: L("丢弃未保存改动", "Drop Unsaved Edits"),
                    explanation: L("把这个文件刚改坏的内容扔掉，直接恢复成上一次存档时的状态。", "Throw away unsaved changes to this file and restore it to the last save point."),
                    isSafe: false
                )
            }

        case .graphNode:
            switch mode {
            case .engineering:
                return .init(
                    title: "Commit Node",
                    explanation: L("左键点击查看本次提交的文件变更与红绿 Diff；右键执行 Checkout / Merge / Cherry-pick / Revert；拖拽到另一节点可快捷合并或变基。", "Click to inspect changed files & diffs; right-click for Checkout / Merge / Cherry-pick / Revert; drag onto another node to merge or rebase."),
                    isSafe: true
                )
            case .plainChinese:
                return .init(
                    title: L("历史版本节点", "Version Node"),
                    explanation: L("左键点击查看修改了哪些文件；右键可回退、建分支或撤销；按住拖拽到其他节点可直接触发合并或摘取。", "Click to view modified files; right-click to rollback, branch, or undo; drag onto another node to merge or cherry-pick."),
                    isSafe: true
                )
            case .saveLoadMetaphor:
                return .init(
                    title: L("历史存档点", "Save Checkpoint"),
                    explanation: L("左键点击查看当时改了什么；右键可以读档、开平行世界或做反悔补丁；按住拖拽到别的存档点可以直接合并世界线！", "Click to inspect changes; right-click to load, fork a timeline, or create an undo patch; drag onto another save to merge timelines!"),
                    isSafe: true
                )
            }
        }
    }
}

// MARK: - DAG Graph Data Models

public enum GitRefKind: String, Codable, Sendable {
    case headBranch
    case localBranch
    case remoteBranch
    case tag
    case headDetached
}

public struct GitRefBadge: Hashable, Sendable {
    public let name: String
    public let kind: GitRefKind

    public init(name: String, kind: GitRefKind) {
        self.name = name
        self.kind = kind
    }
}

public struct GitGraphCommit: Identifiable, Hashable, Sendable {
    public var id: String { fullHash }
    public let fullHash: String
    public let shortHash: String
    public let parentHashes: [String]
    public let author: String
    public let relativeDate: String
    public let refs: [GitRefBadge]
    public let message: String

    public var isHead: Bool {
        refs.contains { $0.kind == .headBranch || $0.kind == .headDetached }
    }

    public var isMergeCommit: Bool {
        parentHashes.count >= 2
    }

    public var primaryBranchName: String? {
        refs.first(where: { $0.kind == .headBranch || $0.kind == .localBranch })?.name
            ?? refs.first(where: { $0.kind == .remoteBranch })?.name
    }
}

public struct GitGraphEdge: Hashable, Sendable {
    public let fromLane: Int
    public let toLane: Int
    public let colorIndex: Int

    public init(fromLane: Int, toLane: Int, colorIndex: Int) {
        self.fromLane = fromLane
        self.toLane = toLane
        self.colorIndex = colorIndex
    }
}

public struct GitGraphRow: Identifiable, Sendable {
    public var id: String { commit.fullHash }
    public let rowIndex: Int
    public let commit: GitGraphCommit
    public let lane: Int
    public let colorIndex: Int
    /// 上半行进入当前行的轨道（来自上一行向下的连线）
    public let upperEdges: [GitGraphEdge]
    /// 下半行从当前行连向下一行的轨道（含主干直连、分叉、合并曲线）
    public let lowerEdges: [GitGraphEdge]
    /// 当前行最大轨道跨度
    public let laneCount: Int
}

public struct GitStashEntry: Identifiable, Hashable, Sendable {
    public var id: Int { index }
    public let index: Int
    public let refName: String
    public let message: String
}

public struct GitCommitFileChange: Identifiable, Hashable, Sendable {
    public var id: String { "\(status):\(relativePath)" }
    public let status: String
    public let relativePath: String
}

// MARK: - Multi-Lane Metro DAG Layout Engine

/// 真实有向无环图 (DAG) 多轨地铁线布局引擎：
/// 按拓扑顺序为每个 Commit 分配稳定泳道与色彩编号，生成平滑分叉/合并连线供矢量绘制。
public enum GitGraphLayoutEngine {
    public static func parseDecorations(_ raw: String) -> [GitRefBadge] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var badges: [GitRefBadge] = []
        for token in trimmed.components(separatedBy: ",") {
            let item = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !item.isEmpty else { continue }
            if item.hasPrefix("HEAD -> ") {
                let branch = String(item.dropFirst("HEAD -> ".count))
                badges.append(GitRefBadge(name: branch, kind: .headBranch))
            } else if item == "HEAD" {
                badges.append(GitRefBadge(name: "HEAD", kind: .headDetached))
            } else if item.hasPrefix("tag: ") {
                let tag = String(item.dropFirst("tag: ".count))
                badges.append(GitRefBadge(name: tag, kind: .tag))
            } else if item.contains("/") {
                badges.append(GitRefBadge(name: item, kind: .remoteBranch))
            } else {
                badges.append(GitRefBadge(name: item, kind: .localBranch))
            }
        }
        return badges
    }

    public static func buildLayout(commits: [GitGraphCommit]) -> [GitGraphRow] {
        guard !commits.isEmpty else { return [] }

        // activeLanes[i] 保存第 i 条轨道当前正在等待连接的 commit fullHash（nil 表示该轨道空位可复用）
        var activeLanes: [String?] = []
        var laneColors: [Int] = []
        var nextColor = 0
        var rows: [GitGraphRow] = []
        rows.reserveCapacity(commits.count)

        func allocateColor() -> Int {
            let c = nextColor
            nextColor = (nextColor + 1) % 8
            return c
        }

        func firstEmptyOrNewLane(for hash: String, preferredColor: Int? = nil) -> (lane: Int, color: Int) {
            if let existing = activeLanes.firstIndex(of: hash) {
                return (existing, laneColors[existing])
            }
            let color = preferredColor ?? allocateColor()
            if let emptyIdx = activeLanes.firstIndex(where: { $0 == nil }) {
                activeLanes[emptyIdx] = hash
                laneColors[emptyIdx] = color
                return (emptyIdx, color)
            }
            activeLanes.append(hash)
            laneColors.append(color)
            return (activeLanes.count - 1, color)
        }

        for (idx, commit) in commits.enumerated() {
            // 1. 记录进入本行上半部分的轨道（所有上一行活跃的非空轨道）
            var upperEdges: [GitGraphEdge] = []
            for (l, maybeHash) in activeLanes.enumerated() where maybeHash != nil {
                upperEdges.append(GitGraphEdge(fromLane: l, toLane: l, colorIndex: laneColors[l]))
            }

            // 2. 找到本提交所在的轨道（若多个轨道指向同一提交，合并到最左边的那一条）
            var matchingLanes: [Int] = []
            for (l, maybeHash) in activeLanes.enumerated() where maybeHash == commit.fullHash {
                matchingLanes.append(l)
            }

            let myLane: Int
            let myColor: Int
            if let primary = matchingLanes.first {
                myLane = primary
                myColor = laneColors[primary]
                // 其余同样汇聚到此提交的轨道，在上半部分弯向 myLane 并释放轨道
                if matchingLanes.count > 1 {
                    for dup in matchingLanes.dropFirst() {
                        let dupColor = laneColors[dup]
                        upperEdges.removeAll { $0.fromLane == dup && $0.toLane == dup }
                        upperEdges.append(GitGraphEdge(fromLane: dup, toLane: myLane, colorIndex: dupColor))
                        activeLanes[dup] = nil
                    }
                }
            } else {
                let allocated = firstEmptyOrNewLane(for: commit.fullHash)
                myLane = allocated.lane
                myColor = allocated.color
            }

            // 3. 为下半部分分配父提交轨道
            var lowerEdges: [GitGraphEdge] = []
            // 先把所有未参与本节点的其他活跃轨道直连向下
            for (l, maybeHash) in activeLanes.enumerated() where l != myLane && maybeHash != nil {
                lowerEdges.append(GitGraphEdge(fromLane: l, toLane: l, colorIndex: laneColors[l]))
            }

            if let firstParent = commit.parentHashes.first {
                // 第一父节点默认沿当前轨道直下；若该父节点已在另一条轨道上等待，则弯过去并释放当前轨道
                if let existingParentLane = activeLanes.firstIndex(of: firstParent), existingParentLane != myLane {
                    lowerEdges.append(GitGraphEdge(fromLane: myLane, toLane: existingParentLane, colorIndex: myColor))
                    activeLanes[myLane] = nil
                } else {
                    activeLanes[myLane] = firstParent
                    lowerEdges.append(GitGraphEdge(fromLane: myLane, toLane: myLane, colorIndex: myColor))
                }

                // 合并提交（第 2+ 父节点）：分叉曲线连向对应父节点轨道
                for extraParent in commit.parentHashes.dropFirst() {
                    let target = firstEmptyOrNewLane(for: extraParent)
                    lowerEdges.append(GitGraphEdge(fromLane: myLane, toLane: target.lane, colorIndex: target.color))
                }
            } else {
                // 根提交，无父节点
                activeLanes[myLane] = nil
            }

            // 裁剪末尾已经清空的轨道，保持图谱紧凑美观
            while activeLanes.last == Optional<String>.none && !activeLanes.isEmpty {
                activeLanes.removeLast()
                laneColors.removeLast()
            }

            let maxLane = max(
                myLane,
                upperEdges.map { max($0.fromLane, $0.toLane) }.max() ?? 0,
                lowerEdges.map { max($0.fromLane, $0.toLane) }.max() ?? 0
            )
            rows.append(GitGraphRow(
                rowIndex: idx,
                commit: commit,
                lane: myLane,
                colorIndex: myColor,
                upperEdges: upperEdges,
                lowerEdges: lowerEdges,
                laneCount: maxLane + 1
            ))
        }

        return rows
    }
}
