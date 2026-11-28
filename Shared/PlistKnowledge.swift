//
//  PlistKnowledge.swift
//  Shared
//
//  plist 键的解释知识库，以及键值的「人类可读摘要」。
//
//  为什么单独一份文件：键的解释是**内容**，不是逻辑。
//  它会被界面直接显示（用户点一个键，右侧告诉他这是什么意思），
//  也会被导出成文档。把它跟读写逻辑分开，将来加键只要动这一个文件。
//
//  覆盖两类 plist：
//    - Info.plist（.app 束里的那个）：CFBundle* / LSUIElement / NS* 之类。
//    - launchd 的 plist（LaunchDaemons / LaunchAgents）：Label / ProgramArguments
//      / KeepAlive / RunAtLoad / ThrottleInterval 之类。
//
//  解释的语言跟随应用语言：中文给中文解释，英文界面给英文解释。
//  所以每个键存两条文案，而不是一条 —— 一条没法既当 key 又当内容。
//

import Foundation

// MARK: - 键的解释

/// 一个 plist 键的解释。
public struct PlistKeyExplanation: Sendable, Equatable {

    /// 键名。
    public let key: String
    /// 中文解释。
    public let chinese: String
    /// 英文解释。
    public let english: String
    /// 这个键属于哪一类 plist。用于「只显示当前类型的相关键」。
    public let category: Category

    public enum Category: String, Sendable, Equatable {
        /// Info.plist 专用。
        case appBundle
        /// launchd plist 专用。
        case launchd
        /// 两边都能出现（如 `Label` 在 Info.plist 里也可能是自定义键）。
        case common

        public var displayName: String {
            switch self {
            case .appBundle: return L10n.t("应用 Info.plist")
            case .launchd:   return L10n.t("launchd 作业")
            case .common:    return L10n.t("通用")
            }
        }
    }

    public init(key: String, chinese: String, english: String, category: Category) {
        self.key = key
        self.chinese = chinese
        self.english = english
        self.category = category
    }

    /// 按当前应用语言取解释。
    public func text(english: Bool) -> String {
        english ? self.english : self.chinese
    }
}

// MARK: - 知识库

/// plist 键的解释库。
public enum PlistKnowledge {

    /// 全部条目。按键名索引。
    public static let all: [PlistKeyExplanation] = [
        // ── launchd：作业本体 ──
        .init(key: "Program",
              chinese: "要执行的程序路径。只有一个可执行文件时用这个；带参数就用 ProgramArguments。",
              english: "Path of the executable to run. Use it for a single binary; use ProgramArguments when there are arguments.",
              category: .launchd),
        .init(key: "ProgramArguments",
              chinese: "启动参数数组。第一个元素是可执行文件路径，其后依次是参数，顺序与命令行里写的相同。",
              english: "Argument array. The first element is the executable path, the rest are its arguments in command-line order.",
              category: .launchd),
        .init(key: "WorkingDirectory",
              chinese: "运行时的当前目录。不写就用 launchd 自己的目录，程序里读相对路径会找不到东西。",
              english: "Working directory for the process. Without it, relative paths in the program resolve against launchd's own directory.",
              category: .launchd),
        .init(key: "EnvironmentVariables",
              chinese: "给进程加的环境变量。整个字典会加在系统环境之上，同名键覆盖系统值。",
              english: "Environment variables added for the process. They sit on top of the system environment, overriding same-named keys.",
              category: .launchd),
        .init(key: "UserName",
              chinese: "以哪个用户身份运行。写了就切换用户，需要 root 权限配置。",
              english: "The user the job runs as. Switching users requires root to configure it.",
              category: .launchd),
        .init(key: "RunAtLoad",
              chinese: "是否在作业载入时立刻启动一次。true 表示开机或加载时就跑，不等 KeepAlive 的条件满足。",
              english: "Whether to start the job once as soon as it is loaded, without waiting for KeepAlive conditions.",
              category: .launchd),
        .init(key: "KeepAlive",
              chinese: "什么时候保持作业活着。可以是 true（一直活着）、也可以是字典，按条件判断（如 SuccessfulExit、NetworkState、PathState）。",
              english: "When the job should stay alive. Either true, or a dictionary of conditions such as SuccessfulExit, NetworkState or PathState.",
              category: .launchd),
        .init(key: "SuccessfulExit",
              chinese: "KeepAlive 字典里的一个条件：为 false 表示进程**正常退出**时重启（退出码非 0 时不重启）。",
              english: "A KeepAlive condition: false restarts the job only after a successful exit, leaving crashes alone.",
              category: .launchd),
        .init(key: "ThrottleInterval",
              chinese: "两次启动之间至少隔多少秒。崩溃退出会频繁重启，这个值用来限流，默认 10 秒。",
              english: "Minimum seconds between launches. It rate-limits restarts after crashes; the default is 10.",
              category: .launchd),
        .init(key: "ProcessType",
              chinese: "作业类型，决定电源管理与优先级：Standard 一般，Background 省电，Interactive 保活跃，Adaptive 按使用情况自动调整。",
              english: "Job type that drives power management and priority: Standard, Background, Interactive or Adaptive.",
              category: .launchd),
        // ── Info.plist：入口与声明 ──
        .init(key: "CFBundleExecutable",
              chinese: "束里真正可执行文件的名字（相对于 Contents/MacOS）。不写就用 CFBundleName。",
              english: "Name of the executable inside Contents/MacOS. Falls back to CFBundleName when absent.",
              category: .appBundle),
        .init(key: "CFBundleIconFile",
              chinese: "图标文件的名字（相对 Contents/Resources，通常是 .icns）。不写就用系统默认图标。",
              english: "Icon file name relative to Contents/Resources, usually an .icns. Without it the system uses a generic icon.",
              category: .appBundle),
        .init(key: "CFBundleURLTypes",
              chinese: "这个应用注册的 URL scheme 数组。每项含 CFBundleURLName 与 CFBundleURLSchemes，注册后别的程序就能用该 scheme 唤起它。",
              english: "URL schemes the app registers. Each entry has CFBundleURLName and CFBundleURLSchemes; other apps can then reach it through that scheme.",
              category: .appBundle),
        .init(key: "CFBundleDocumentTypes",
              chinese: "这个应用能打开哪些文件类型。LSItemContentTypes 里写 UTI（如 com.apple.itunes.ipa），系统据此把文件关联到它。",
              english: "File types the app can open. LSItemContentTypes lists UTIs such as com.apple.itunes.ipa, which is how the system associates files with it.",
              category: .appBundle),
        .init(key: "LSUIElement",
              chinese: "true 表示不显示 Dock 图标也不抢焦点，只在菜单栏或后台运行。Agent 类应用都靠它。",
              english: "true keeps the app out of the Dock and out of focus, running only in the menu bar or background.",
              category: .appBundle),
        .init(key: "LSMinimumSystemVersion",
              chinese: "最低可运行的 macOS 版本。写高了系统会直接拒绝启动这个应用。",
              english: "Lowest macOS version the app can run on. Setting it too high makes the system refuse to launch it.",
              category: .appBundle),
        .init(key: "NSPrincipalClass",
              chinese: "应用 delegate 的类名。SwiftUI 应用用 @main 时一般不写这个键。",
              english: "Class name of the app delegate. SwiftUI apps that use @main usually omit this key.",
              category: .appBundle),
        .init(key: "NSHumanReadableCopyright",
              chinese: "关于窗口里显示的版权文字。纯展示用，不影响授权。",
              english: "Copyright text shown in the About window. Cosmetic only.",
              category: .appBundle),
        .init(key: "CFBundleSupportedPlatforms",
              chinese: "支持的平台数组，写 iPhoneOS 表示这是 iOS 应用。macOS 上跑 iOS 应用时系统靠它区分。",
              english: "Supported platforms array; iPhoneOS marks the bundle as an iOS app, which is how macOS tells iOS apps apart.",
              category: .appBundle),
        .init(key: "UIDeviceFamily",
              chinese: "支持的设备族：1 = iPhone，2 = iPad。系统按它决定窗口比例、坐标范围与内存上限。",
              english: "Supported device families: 1 for iPhone, 2 for iPad. The system uses it to pick window proportions, coordinate ranges and memory limits.",
              category: .appBundle),
        // ── Info.plist：束与身份 ──
        .init(key: "CFBundleIdentifier",
              chinese: "应用的唯一标识符。反向 DNS 形式，由开发者自己定，跨版本必须保持不变 —— 改掉之后钥匙串里的授权、偏好设置都会对不上，系统会当成另一个应用。",
              english: "The app's unique identifier, in reverse-DNS form. It must stay stable across versions: changing it makes keychain items and preferences look like they belong to a different app.",
              category: .appBundle),
        .init(key: "CFBundleName",
              chinese: "束名。系统各处显示文件名时用它兜底。",
              english: "Bundle name, used as a fallback when the system needs a display name.",
              category: .appBundle),
        .init(key: "CFBundleDisplayName",
              chinese: "用户在界面上看到的名字（Finder、应用菜单）。没写就用 CFBundleName。",
              english: "The name shown to users (Finder, app menus). Falls back to CFBundleName.",
              category: .appBundle),
        .init(key: "CFBundleExecutable",
              chinese: "可执行文件名（相对 Contents/MacOS/）。改错会导致应用起不来。",
              english: "The executable's file name, relative to Contents/MacOS/. A wrong value prevents the app from launching.",
              category: .appBundle),
        .init(key: "CFBundlePackageType",
              chinese: "束类型。APPL 表示普通应用，BNDL 是辅助工具，FMWK 是框架。",
              english: "Bundle type: APPL for a regular app, BNDL for a helper tool, FMWK for a framework.",
              category: .appBundle),
        .init(key: "CFBundleVersion",
              chinese: "开发版本号（构建号）。每次构建都会变。",
              english: "The build version number. Changes on every build.",
              category: .appBundle),
        .init(key: "CFBundleShortVersionString",
              chinese: "发行版本号（用户看到的 1.2.3）。",
              english: "The release version number users see, e.g. 1.2.3.",
              category: .appBundle),
        .init(key: "CFBundlePackageType",
              chinese: "束类型。APPL 表示普通应用，BNDL 是辅助工具，FMWK 是框架。",
              english: "Bundle type: APPL for a regular app, BNDL for a helper tool, FMWK for a framework.",
              category: .appBundle),
        .init(key: "CFBundleInfoDictionaryVersion",
              chinese: "Info.plist 自身的格式版本，通常是 6.0，不用改。",
              english: "The Info.plist format version, normally 6.0. Nothing to change here.",
              category: .appBundle),
        .init(key: "CFBundleSignature",
              chinese: "四字符签名，遗留字段，现代应用基本不用。",
              english: "A legacy four-character signature; modern apps leave it out.",
              category: .appBundle),

        // ── Info.plist：窗口与行为 ──
        .init(key: "LSUIElement",
              chinese: "设为 true（或 1）时应用不显示在 Dock 栏、不出现在 Force Quit 窗口，只在菜单栏有图标。菜单栏应用与后台 agent 都要开。",
              english: "When true (or 1) the app has no Dock icon and does not appear in Force Quit; it lives only in the menu bar. Menu bar apps and background agents need this.",
              category: .appBundle),
        .init(key: "LSBackgroundOnly",
              chinese: "设为 true 时应用纯后台运行：不显示界面、不抢焦点，但仍然占一个进程。",
              english: "When true the app runs purely in the background: no UI, no focus, but still a process.",
              category: .appBundle),
        .init(key: "LSMinimumSystemVersion",
              chinese: "最低系统版本。低于这个版本的 macOS 上应用不会启动。",
              english: "The minimum macOS version. The app refuses to launch on older systems.",
              category: .appBundle),
        .init(key: "NSHighResolutionCapable",
              chinese: "设为 true 表示支持 Retina 屏。macOS 26 之后的系统默认支持，一般不用写。",
              english: "True means the app supports Retina displays. Recent macOS versions assume this, so the key is usually omitted.",
              category: .appBundle),
        .init(key: "NSPrincipalClass",
              chinese: "主对象类名（一般是 NSApplication）。极少需要改。",
              english: "The main object's class name, normally NSApplication. Rarely changed.",
              category: .appBundle),
        .init(key: "NSAppleEventsUsageDescription",
              chinese: "应用要发送 Apple 事件（控制别的 app）时显示的用途说明。缺这一句，系统会直接拒绝发送。",
              english: "The usage string shown when the app sends Apple events to control other apps. Without it the system refuses to send them.",
              category: .appBundle),
        .init(key: "NSSystemAdministrationUsageDescription",
              chinese: "应用要修改系统级设置时显示的用途说明。",
              english: "The usage string shown when the app modifies system-wide settings.",
              category: .appBundle),
        .init(key: "NSLocalNetworkUsageDescription",
              chinese: "应用要访问局域网时显示的用途说明。macOS 15 之后不写就会弹「未授权」。",
              english: "The usage string shown when the app accesses the local network. Recent macOS versions deny access without it.",
              category: .appBundle),
        .init(key: "NSCameraUsageDescription",
              chinese: "使用摄像头时的用途说明。",
              english: "The usage string shown when the app uses the camera.",
              category: .appBundle),
        .init(key: "NSMicrophoneUsageDescription",
              chinese: "使用麦克风时的用途说明。",
              english: "The usage string shown when the app uses the microphone.",
              category: .appBundle),
        .init(key: "NSUserActivityTypes",
              chinese: "应用声明支持的 NSUserActivity 类型，供 Handoff 与 Spotlight 使用。",
              english: "The NSUserActivity types the app supports, used by Handoff and Spotlight.",
              category: .appBundle),
        .init(key: "CFBundleDocumentTypes",
              chinese: "应用能打开的文档类型声明（扩展名、UTI、角色）。",
              english: "Declarations of the document types the app can open (extension, UTI, role).",
              category: .appBundle),
        .init(key: "CFBundleURLTypes",
              chinese: "应用注册的 URL scheme，例如把 myapp:// 交给这个应用处理。",
              english: "URL schemes the app registers, e.g. handling myapp:// links.",
              category: .appBundle),
        .init(key: "LSApplicationCategoryType",
              chinese: "应用分类，决定在「关于本机 → 屏幕使用时间」等地方归到哪一类。",
              english: "The app category, used for grouping in Screen Time and similar places.",
              category: .appBundle),
        .init(key: "ITSAppUsesNonExemptEncryption",
              chinese: "声明是否使用非豁免加密。设为 false 可以免去出口合规问卷。",
              english: "Declares whether the app uses non-exempt encryption. Setting it to false skips the export compliance questionnaire.",
              category: .appBundle),
        .init(key: "NSHumanReadableCopyright",
              chinese: "关于窗口里显示的版权声明。",
              english: "The copyright notice shown in the About window.",
              category: .appBundle),
        .init(key: "LSMinimumSystemVersionByVersion",
              chinese: "按 macOS 版本分别指定最低版本。少见。",
              english: "Per-macOS-version minimum versions. Rarely used.",
              category: .appBundle),
        .init(key: "NSAppTransportSecurity",
              chinese: "App Transport Security 配置：是否允许明文 HTTP、是否允许任意载入。",
              english: "App Transport Security settings: whether plain HTTP and arbitrary loads are allowed.",
              category: .appBundle),
        .init(key: "NSRequiresAquaSystemAppearance",
              chinese: "设为 false 让应用保持深色外观，不跟随系统。",
              english: "False keeps the app in dark appearance instead of following the system.",
              category: .appBundle),
        .init(key: "NSSupportsAutomaticTermination",
              chinese: "设为 false 表示应用不参与系统的自动终止优化。",
              english: "False opts the app out of automatic termination.",
              category: .appBundle),
        .init(key: "NSSupportsSuddenTermination",
              chinese: "遗留字段，早期的「立即退出」支持。",
              english: "A legacy key for immediate termination support.",
              category: .appBundle),

        // ── launchd 作业 ──
        .init(key: "Label",
              chinese: "作业的唯一标识符，全小写反向 DNS 形式。launchd 用它认作业，重复的 Label 会互相顶掉。",
              english: "The job's unique identifier, lower-case reverse-DNS. launchd identifies jobs by this; duplicate labels displace each other.",
              category: .launchd),
        .init(key: "Program",
              chinese: "要运行的**可执行文件绝对路径**。写相对路径或不存在的路径，作业会一直启动失败。",
              english: "The absolute path of the executable to run. A relative path or a missing file makes the job fail to start.",
              category: .launchd),
        .init(key: "ProgramArguments",
              chinese: "传给可执行文件的参数数组，第 0 项是程序路径。写了这项就用它，不再看 Program。",
              english: "The argument array passed to the executable; element 0 is the program path. When present it replaces Program.",
              category: .launchd),
        .init(key: "RunAtLoad",
              chinese: "设为 true 时作业在 launchd 载入时立刻启动一次。多数常驻服务都要开。",
              english: "True starts the job once when launchd loads it. Most resident services need this.",
              category: .launchd),
        .init(key: "KeepAlive",
              chinese: "是否让作业一直活着。true = 永远；false = 不主动保活；字典 = 按条件保活（如 SuccessfulExit、PathState、NetworkState）。",
              english: "Whether the job should stay alive: true keeps it running forever, false does not, a dictionary keeps it alive conditionally (SuccessfulExit, PathState, NetworkState).",
              category: .launchd),
        .init(key: "ThrottleInterval",
              chinese: "两次启动之间的最小间隔（秒）。作业反复崩溃时 launchd 靠它退避，防止无限重启风暴。",
              english: "Minimum interval in seconds between launches. launchd uses it to back off when a job keeps crashing.",
              category: .launchd),
        .init(key: "ExitTimeOut",
              chinese: "作业收到停止信号后，允许它自行退出的时间（秒）。超时后 launchd 会 SIGKILL。",
              english: "Seconds the job may take to exit after a stop signal. launchd sends SIGKILL after this.",
              category: .launchd),
        .init(key: "StartCalendarInterval",
              chinese: "按日历定时启动。值是字典（分、时、日、星期、月）或字典数组（多次触发）。",
              english: "Scheduled launches. The value is a dictionary (minute, hour, day, weekday, month) or an array of them for multiple triggers.",
              category: .launchd),
        .init(key: "StartInterval",
              chinese: "每隔多少秒启动一次。与 StartCalendarInterval 同时存在时 launchd 只会用其中一个。",
              english: "Launch every N seconds. When StartCalendarInterval is also present launchd uses only one of them.",
              category: .launchd),
        .init(key: "WatchPaths",
              chinese: "监控这些路径；任何一个变化就启动作业一次（常用于轮转日志）。",
              english: "Paths to watch; a change to any of them launches the job once, commonly used for log rotation.",
              category: .launchd),
        .init(key: "QueueDirectories",
              chinese: "监控这些目录；有新文件出现就启动作业。",
              english: "Directories to watch; new files in them launch the job.",
              category: .launchd),
        .init(key: "WorkingDirectory",
              chinese: "作业的工作目录。作业自己 chdir 到这里。",
              english: "The job's working directory; the job chdir's into it.",
              category: .launchd),
        .init(key: "EnvironmentVariables",
              chinese: "传给作业的环境变量字典。",
              english: "Environment variables passed to the job.",
              category: .launchd),
        .init(key: "UserName",
              chinese: "以哪个用户身份运行。写错或用户不存在，作业会加载失败。",
              english: "The user the job runs as. A wrong or missing user makes the job fail to load.",
              category: .launchd),
        .init(key: "GroupName",
              chinese: "以哪个组身份运行。",
              english: "The group the job runs as.",
              category: .launchd),
        .init(key: "ProcessType",
              chinese: "作业的调度类别：Standard、Background、Interactive、Adaptive。Background 会被系统降权。",
              english: "The job's scheduling class: Standard, Background, Interactive or Adaptive. Background jobs are deprioritised by the system.",
              category: .launchd),
        .init(key: "StandardOutPath",
              chinese: "标准输出写到哪个文件。文件由 launchd 创建，属主是 root。",
              english: "Where standard output is written. launchd creates the file, owned by root.",
              category: .launchd),
        .init(key: "StandardErrorPath",
              chinese: "标准错误写到哪个文件。",
              english: "Where standard error is written.",
              category: .launchd),
        .init(key: "StandardInPath",
              chinese: "标准输入从哪个文件读。",
              english: "Where standard input is read from.",
              category: .launchd),
        .init(key: "LimitLoadToSessionType",
              chinese: "限制作业只在哪种登录会话里运行（Aqua、Background、System）。写错会导致作业永远不被启动。",
              english: "Restricts the job to a login session type (Aqua, Background, System). A wrong value means the job never starts.",
              category: .launchd),
        .init(key: "SessionCreate",
              chinese: "是否由 launchd 为这个作业创建一个新的引导会话。",
              english: "Whether launchd creates a new bootstrap session for the job.",
              category: .launchd),
        .init(key: "AssociatedBundleIdentifiers",
              chinese: "把作业与某些 bundle id 关联起来，登录该应用时一并启动。",
              english: "Associates the job with bundle identifiers so it starts when those apps log in.",
              category: .launchd),
        .init(key: "MachServices",
              chinese: "作业注册的 mach 服务名。别的进程通过这个名字找它。",
              english: "Mach service names the job registers; other processes look it up by these names.",
              category: .launchd),
        .init(key: "LowPriorityIO",
              chinese: "设为 true 让作业的磁盘 IO 优先级低于其他作业。",
              english: "True gives the job lower disk I/O priority than other jobs.",
              category: .launchd),
        .init(key: "AbandonProcessGroup",
              chinese: "设为 true 时，launchd 退出后不带走作业的整个进程组。",
              english: "True leaves the job's whole process group running after launchd exits.",
              category: .launchd),
        .init(key: "TimeOut",
              chinese: "作业被认为挂起之前的超时时间（秒）。超时后 launchd 会杀掉它。",
              english: "Seconds before a hung job is considered stuck and gets killed.",
              category: .launchd),
        .init(key: "Nice",
              chinese: "作业的初始 nice 值（-20 到 19）。负值会抢 CPU，正值让出 CPU。",
              english: "The job's initial nice value, -20 to 19. Negative values grab CPU; positive values give it up.",
              category: .launchd),
        .init(key: "RootDirectory",
              chinese: "作业的 chroot 根目录（macOS 不支持这项，会被忽略）。",
              english: "The job's chroot root. macOS ignores this key.",
              category: .launchd),
        .init(key: "EnableTransactions",
              chinese: "遗留字段，与事务系统相关，现代 launchd 不再实现。",
              english: "A legacy key tied to the transaction system, no longer implemented by modern launchd.",
              category: .launchd),
        .init(key: "LaunchOnlyOnce",
              chinese: "遗留字段，现代 launchd 不再实现。",
              english: "A legacy key that modern launchd no longer implements.",
              category: .launchd)
    ]

    /// 按键名索引。
    private static let index: [String: PlistKeyExplanation] = {
        var map: [String: PlistKeyExplanation] = [:]
        for item in all {
            // 同名键（不同分类）以先出现的为准。
            if map[item.key] == nil {
                map[item.key] = item
            }
        }
        return map
    }()

    /// 查一个键的解释。查不到返回 nil。
    public static func explanation(for key: String) -> PlistKeyExplanation? {
        index[key]
    }

    /// 按当前 plist 类型筛出相关的键。
    ///
    /// 类型判不出来时返回全部 —— 宁可多给几条解释，也不要让用户以为
    /// 「这个键没有说明」就是「这个键不重要」。
    public static func explanations(for category: PlistKeyExplanation.Category?) -> [PlistKeyExplanation] {
        guard let category else { return all }
        return all.filter { $0.category == category || $0.category == .common }
    }
}

// MARK: - 键值的可读摘要

/// 把 plist 里的值渲染成一行人话。
public enum PlistValueFormatter {

    /// 值的类型标签。
    public static func typeName(of value: Any) -> String {
        switch value {
        case is String:   return L10n.t("字符串")
        case is Bool:     return L10n.t("布尔")
        case is Int:      return L10n.t("整数")
        case is Double, is Float, is NSNumber: return L10n.t("数字")
        case is [Any]:    return L10n.t("数组")
        case is [String: Any]: return L10n.t("字典")
        case is Data:     return L10n.t("数据")
        case is Date:     return L10n.t("日期")
        default:          return L10n.t("未知")
        }
    }

    /// 英文类型标签。
    public static func typeNameEnglish(of value: Any) -> String {
        switch value {
        case is String:   return "String"
        case is Bool:     return "Boolean"
        case is Int:      return "Integer"
        case is Double, is Float, is NSNumber: return "Number"
        case is [Any]:    return "Array"
        case is [String: Any]: return "Dictionary"
        case is Data:     return "Data"
        case is Date:     return "Date"
        default:          return "Unknown"
        }
    }

    /// 值的简短摘要（列表里显示用）。
    public static func summary(of value: Any) -> String {
        switch value {
        case let string as String:
            return string.isEmpty ? "（空字符串）" : string
        case let bool as Bool:
            return bool ? "true" : "false"
        case let number as NSNumber:
            return number.stringValue
        case let array as [Any]:
            return L10n.f("[{0} 项]", array.count)
        case let dict as [String: Any]:
            return L10n.f("{{0} 项}", dict.count)
        case let data as Data:
            return L10n.f("{0} 字节", data.count)
        case let date as Date:
            return ISO8601DateFormatter().string(from: date)
        default:
            return String(describing: value)
        }
    }

    /// 值的完整文本（编辑面板里显示用）。
    public static func detailedText(of value: Any) -> String {
        switch value {
        case let array as [Any]:
            return array.map { summary(of: $0) }.joined(separator: ", ")
        case let dict as [String: Any]:
            return dict.keys.sorted().map { "\($0) = \(summary(of: dict[$0]!))" }
                .joined(separator: "\n")
        default:
            return summary(of: value)
        }
    }

    // MARK: - 编辑框里的可编辑文本

    /// 把一个值转成编辑框里的初始文本。
    ///
    /// 与 `summary` 的区别：这里给的是**可再解析回去**的原文。
    /// 例如字符串不加引号、布尔写成 `true`/`false`、数字不带单位。
    /// `summary` 会写「（空字符串）」这类给人看的提示，
    /// 那个放回输入框就再也解析不出来了。
    public static func editableText(of value: Any) -> String {
        switch value {
        case let string as String:
            return string
        case let bool as Bool:
            return bool ? "true" : "false"
        case let number as NSNumber:
            return number.stringValue
        case let data as Data:
            return data.base64EncodedString()
        case let date as Date:
            return ISO8601DateFormatter().string(from: date)
        default:
            return String(describing: value)
        }
    }

    /// 按「原值是什么类型」解析用户输入。
    ///
    /// 为什么要看原值类型：同一个输入框，原值是整数时「30」应当是 Int，
    /// 原值是字符串时「30」应当仍然是字符串。不按原类型解析的话，
    /// 改一个字符串键会把它悄悄变成数字，plist 的语义就变了。
    ///
    /// - Returns: 解析失败返回 nil（类型对不上，界面要提示）。
    public static func parse(_ raw: String, like original: Any) -> Any? {
        switch original {
        case is Bool:
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "yes", "1":  return true
            case "false", "no", "0":  return false
            default:                   return nil
            }
        case let number as NSNumber:
            // 区分整数与小数：原值是整数时只接受整数。
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let isInteger = CFNumberIsFloatType(number) == false
            if isInteger {
                return Int(trimmed)
            }
            return Double(trimmed)
        case is Data:
            return Data(base64Encoded: raw.trimmingCharacters(in: .whitespacesAndNewlines))
        case is Date:
            return ISO8601DateFormatter().date(from: raw.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            // 字符串（以及任何没识别的类型）按原文当字符串。
            return raw
        }
    }
}
