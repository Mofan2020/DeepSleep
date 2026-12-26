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
              category: .launchd),
        .init(key: "StandardOutPath", chinese: "标准输出写到这个文件", english: "Where standard output is written", category: .launchd),
        .init(key: "StandardErrorPath", chinese: "标准错误写到这个文件", english: "Where standard error is written", category: .launchd),
        .init(key: "StandardInPath", chinese: "标准输入从这个文件读", english: "Where standard input is read from", category: .launchd),
        .init(key: "Umask", chinese: "创建文件时的权限掩码（八进制）", english: "File mode mask applied when creating files (octal)", category: .launchd),
        .init(key: "Nice", chinese: "进程优先级偏移，负数表示更高", english: "Process priority offset; negative means higher", category: .launchd),
        .init(key: "LowPriorityIO", chinese: "降低磁盘 I/O 优先级", english: "Run disk I/O at low priority", category: .launchd),
        .init(key: "HighPriorityIO", chinese: "提高磁盘 I/O 优先级", english: "Run disk I/O at high priority", category: .launchd),
        .init(key: "IOServiceClass", chinese: "后台作业的 I/O 与调度等级", english: "I/O and scheduling class for background jobs", category: .launchd),
        .init(key: "TimeOut", chinese: "等待作业停止的超时秒数", english: "Seconds to wait for the job to stop", category: .launchd),
        .init(key: "ExitTimeOut", chinese: "作业退出后仍可访问资源的秒数", english: "Seconds the exited job stays reachable for cleanup", category: .launchd),
        .init(key: "ExitTimeInterval", chinese: "两次运行之间的最小间隔秒数", english: "Minimum seconds between runs", category: .launchd),
        .init(key: "AbandonProcessGroup", chinese: "父进程退出时是否放弃子进程组", english: "Abandon the child process group when the parent exits", category: .launchd),
        .init(key: "SessionCreate", chinese: "是否由 launchd 创建新的会话", english: "Have launchd create a new session for the job", category: .launchd),
        .init(key: "LimitLoadToSessionType", chinese: "限制作业只在某种登录会话里运行", english: "Restrict the job to certain session types", category: .launchd),
        .init(key: "EnableTransactions", chinese: "是否为作业启用事务支持", english: "Enable transaction support for the job", category: .launchd),
        .init(key: "EnableSecureCoding", chinese: "是否启用安全编码（沙箱）", english: "Enable secure coding restrictions for the job", category: .launchd),
        .init(key: "AssociatedBundleIdentifiers", chinese: "与该作业关联的 App bundle 标识数组", english: "App bundle identifiers associated with the job", category: .launchd),
        .init(key: "WatchPaths", chinese: "监视这些路径，变化时重新加载作业", english: "Paths watched for changes that reload the job", category: .launchd),
        .init(key: "QueueDirectories", chinese: "监视这些目录，变化时重新加载作业", english: "Directories watched for changes that reload the job", category: .launchd),
        .init(key: "StartOnMount", chinese: "磁盘挂载后启动作业", english: "Start the job when a filesystem is mounted", category: .launchd),
        .init(key: "StartInterval", chinese: "每隔多少秒启动一次", english: "Run the job every N seconds", category: .launchd),
        .init(key: "StartCalendarInterval", chinese: "按日历周期启动，可以是数组", english: "Run the job on a calendar schedule; may be an array", category: .launchd),
        .init(key: "OnDemand", chinese: "按需启动，接到请求时才运行", english: "Run only on demand when a request arrives", category: .launchd),
        .init(key: "RootDirectory", chinese: "作业的工作根目录", english: "Root directory for the job", category: .launchd),
        .init(key: "LaunchOnlyOnce", chinese: "同一会话内只启动一次", english: "Run at most once per session", category: .launchd),
        .init(key: "LegacyTimers", chinese: "使用旧式的定时器机制", english: "Use the legacy timer mechanism", category: .launchd),
        .init(key: "EventMonitor", chinese: "事件监控型作业，不能常驻", english: "Event monitor job; it does not stay resident", category: .launchd),
        .init(key: "Watchdog", chinese: "看门狗超时秒数，超时后重启作业", english: "Watchdog timeout in seconds before the job is restarted", category: .launchd),
        .init(key: "ServiceIPC", chinese: "该作业是 Mach 服务，用 mach service 名标识", english: "The job is a Mach service identified by this name", category: .launchd),
        .init(key: "MachServices", chinese: "该作业注册的 Mach 服务名数组", english: "Mach service names the job registers", category: .launchd),
        .init(key: "GroupName", chinese: "以哪个用户组身份运行", english: "Group the job runs as", category: .launchd),
        .init(key: "ProcessType", chinese: "作业类型，影响资源与调度策略", english: "Job type affecting resource and scheduling policy", category: .launchd),
        .init(key: "ThrottleInterval", chinese: "崩溃后重启前的节流间隔秒数", english: "Seconds to wait before restarting after a crash", category: .launchd),
        .init(key: "KeepAlive", chinese: "是否常驻；也可写成字典按成功状态区分", english: "Keep the job running; may be a dictionary keyed by success", category: .launchd),
        .init(key: "RunAtLoad", chinese: "加载作业时是否立即启动", english: "Start the job as soon as it is loaded", category: .launchd),
        .init(key: "Disabled", chinese: "作业是否被禁用", english: "Whether the job is disabled", category: .launchd),
        .init(key: "Program", chinese: "要执行的可执行文件绝对路径", english: "Absolute path of the executable to run", category: .launchd),
        .init(key: "ProgramArguments", chinese: "传给可执行文件的参数数组，第 0 项通常是程序本身", english: "Arguments passed to the executable; item 0 is usually the program itself", category: .launchd),
        .init(key: "WorkingDirectory", chinese: "进程的工作目录", english: "Working directory of the process", category: .launchd),
        .init(key: "UserName", chinese: "以哪个用户身份运行", english: "User the job runs as", category: .launchd),
        .init(key: "EnvironmentVariables", chinese: "传给进程的环境变量字典", english: "Environment variables passed to the process", category: .launchd),
        .init(key: "Label", chinese: "作业的唯一标识", english: "Unique identifier of the job", category: .common),
        .init(key: "BundleIdentifier", chinese: "App 的唯一标识", english: "Unique identifier of the app", category: .common),
        .init(key: "ShortVersionString", chinese: "面向用户显示的版本号", english: "Version shown to users", category: .appBundle),
        .init(key: "CFBundleVersion", chinese: "构建版本号（内部递增）", english: "Build version that increments internally", category: .appBundle),
        .init(key: "LSMinimumSystemVersion", chinese: "App 要求的最低 macOS 版本", english: "The minimum macOS version the app runs on", category: .appBundle),
        .init(key: "MinimumOSVersion", chinese: "App 要求的最低系统版本", english: "The minimum OS version the app runs on", category: .appBundle),
        .init(key: "CFBundleName", chinese: "App 名称，限 16 个字符", english: "App name, up to 16 characters", category: .appBundle),
        .init(key: "CFBundleDisplayName", chinese: "界面上显示的名字", english: "Name shown in the interface", category: .appBundle),
        .init(key: "CFBundlePackageType", chinese: "包类型，APPL 表示应用", english: "Package type; APPL means application", category: .appBundle),
        .init(key: "CFBundleSignature", chinese: "包签名字符串", english: "Package signature string", category: .appBundle),
        .init(key: "CFBundleInfoDictionaryVersion", chinese: "Info.plist 格式版本", english: "Version of the Info.plist format", category: .appBundle),
        .init(key: "CFBundleDevelopmentRegion", chinese: "开发时使用的语言区域", english: "Language region used during development", category: .appBundle),
        .init(key: "CFBundleLocalizations", chinese: "App 支持的语言区域数组", english: "Language regions the app supports", category: .appBundle),
        .init(key: "CFBundleAllowMixedLocalizations", chinese: "是否允许混用多种语言区域", english: "Allow mixing multiple localizations", category: .appBundle),
        .init(key: "CFBundleIconFile", chinese: "图标文件名（不含扩展名）", english: "Icon file name without extension", category: .appBundle),
        .init(key: "CFBundleIconName", chinese: "资源目录里的图标名", english: "Icon name inside the asset catalog", category: .appBundle),
        .init(key: "CFBundleIcons", chinese: "各尺寸图标字典，含 icns 与各尺寸图片", english: "Icon dictionary with the icns file and per-size images", category: .appBundle),
        .init(key: "CFBundleResourceSpecification", chinese: "旧版资源规格文件名", english: "Legacy resource specification file name", category: .appBundle),
        .init(key: "CFBundleDocumentTypes", chinese: "App 能打开的文档类型", english: "Document types the app can open", category: .appBundle),
        .init(key: "CFBundleTypeExtensions", chinese: "旧版文档扩展名映射", english: "Legacy mapping of document extensions", category: .appBundle),
        .init(key: "LSItemContentTypes", chinese: "该类型处理的 UTI 数组", english: "UTIs handled by this type", category: .appBundle),
        .init(key: "LSHandlerRank", chinese: "处理该类型的优先级", english: "How strongly the app claims the type", category: .appBundle),
        .init(key: "LSEnvironment", chinese: "App 运行的环境声明", english: "Environment the app declares", category: .appBundle),
        .init(key: "LSUIElement", chinese: "是否为不显示 Dock 图标的辅助 App", english: "Run as a background agent with no Dock icon", category: .appBundle),
        .init(key: "LSBackgroundOnly", chinese: "是否只能在后台运行", english: "Run only in the background", category: .appBundle),
        .init(key: "LSMultipleInstancesProhibited", chinese: "是否禁止同时运行多个实例", english: "Forbid more than one instance at a time", category: .appBundle),
        .init(key: "LSSharedFileList", chinese: "旧版共享文件列表", english: "Legacy shared file list membership", category: .appBundle),
        .init(key: "LSApplicationCategoryType", chinese: "App 分类，影响「关于本机」里的归类", english: "App category used for grouping on this Mac", category: .appBundle),
        .init(key: "LSArchitecturePriority", chinese: "支持的架构优先级", english: "Priority order of supported architectures", category: .appBundle),
        .init(key: "NSPrincipalClass", chinese: "主类的名字", english: "Name of the principal class", category: .appBundle),
        .init(key: "NSExtension", chinese: "App 扩展的配置字典", english: "Configuration dictionary for app extensions", category: .appBundle),
        .init(key: "NSExtensionPointIdentifier", chinese: "扩展的扩展点标识", english: "Extension point identifier of the extension", category: .appBundle),
        .init(key: "NSExtensionPrincipalClass", chinese: "扩展的主类名", english: "Principal class of the extension", category: .appBundle),
        .init(key: "NSHumanReadableCopyright", chinese: "版权声明文字", english: "Copyright notice text", category: .appBundle),
        .init(key: "NSHumanReadableUsageDescription", chinese: "用途说明文字，系统会显示给用户", english: "Usage description shown to the user by the system", category: .appBundle),
        .init(key: "NSAppleEventsUsageDescription", chinese: "发送 Apple 事件的说明", english: "Description for sending Apple events", category: .appBundle),
        .init(key: "NSCameraUsageDescription", chinese: "使用相机的说明", english: "Description for camera access", category: .appBundle),
        .init(key: "NSMicrophoneUsageDescription", chinese: "使用麦克风的说明", english: "Description for microphone access", category: .appBundle),
        .init(key: "NSPhotoLibraryUsageDescription", chinese: "使用照片库的说明", english: "Description for photo library access", category: .appBundle),
        .init(key: "NSPhotoLibraryAddUsageDescription", chinese: "向照片图库添加内容的说明", english: "Description for adding to the photo library", category: .appBundle),
        .init(key: "NSLocationUsageDescription", chinese: "使用定位的说明", english: "Description for location access", category: .appBundle),
        .init(key: "NSContactsUsageDescription", chinese: "使用通讯录的说明", english: "Description for contacts access", category: .appBundle),
        .init(key: "NSCalendarsUsageDescription", chinese: "使用日历的说明", english: "Description for calendar access", category: .appBundle),
        .init(key: "NSRemindersUsageDescription", chinese: "使用提醒事项的说明", english: "Description for reminders access", category: .appBundle),
        .init(key: "NSBluetoothAlwaysUsageDescription", chinese: "使用蓝牙的说明", english: "Description for Bluetooth access", category: .appBundle),
        .init(key: "NSLocalNetworkUsageDescription", chinese: "访问本地网络的说明", english: "Description for local network access", category: .appBundle),
        .init(key: "ITSAppUsesNonExemptEncryption", chinese: "是否使用非豁免加密", english: "Whether the app uses non-exempt encryption", category: .appBundle),
        .init(key: "ITSEncryptionExportComplianceCode", chinese: "出口合规代码", english: "Export compliance code", category: .appBundle),
        .init(key: "NSAppTransportSecurity", chinese: "App Transport Security 配置", english: "App Transport Security settings", category: .appBundle),
        .init(key: "NSAllowsArbitraryLoads", chinese: "是否允许任意 HTTP 加载", english: "Allow arbitrary HTTP loads", category: .appBundle),
        .init(key: "NSExceptionDomains", chinese: "ATS 例外域名字典", english: "Domains exempt from ATS", category: .appBundle),
        .init(key: "UILaunchScreen", chinese: "启动屏配置字典", english: "Launch screen configuration", category: .appBundle),
        .init(key: "UILaunchStoryboardName", chinese: "启动用的 storyboard 名", english: "Storyboard used at launch", category: .appBundle),
        .init(key: "UIRequiredDeviceCapabilities", chinese: "运行所需的硬件能力数组", english: "Hardware capabilities the app requires", category: .appBundle),
        .init(key: "UISupportedInterfaceOrientations", chinese: "支持的界面方向数组", english: "Supported interface orientations", category: .appBundle),
        .init(key: "UIAppFonts", chinese: "要注册的字体文件名数组", english: "Font files to register", category: .appBundle),
        .init(key: "UIStatusBarHidden", chinese: "是否隐藏状态栏", english: "Hide the status bar", category: .appBundle),
        .init(key: "UIViewControllerBasedStatusBarAppearance", chinese: "状态栏外观是否由视图控制器决定", english: "Let view controllers control the status bar", category: .appBundle),
        .init(key: "UTExportedTypeDeclarations", chinese: "本 App 导出的 UTI 声明", english: "UTI declarations exported by this app", category: .appBundle),
        .init(key: "UTImportedTypeDeclarations", chinese: "本 App 导入的 UTI 声明", english: "UTI declarations imported by this app", category: .appBundle),
        .init(key: "UTTypeIdentifier", chinese: "UTI 标识符", english: "Uniform type identifier", category: .appBundle),
        .init(key: "UTTypeDescription", chinese: "UTI 的显示名称", english: "Display name of the UTI", category: .appBundle),
        .init(key: "UTTypeConformsTo", chinese: "该 UTI 遵循的父类型数组", english: "Parent types this UTI conforms to", category: .appBundle),
        .init(key: "UTTypeTagSpecification", chinese: "UTI 的标签规格字典", english: "Tag specification dictionary of the UTI", category: .appBundle),
        .init(key: "public.filename-extension", chinese: "文件名扩展名标签", english: "Filename extension tag", category: .common),
        .init(key: "public.mime-type", chinese: "MIME 类型标签", english: "MIME type tag", category: .common),
        .init(key: "public.data", chinese: "通用数据类型", english: "Generic data type", category: .common),
        .init(key: "public.content", chinese: "通用内容类型", english: "Generic content type", category: .common),
        .init(key: "public.item", chinese: "通用条目类型", english: "Generic item type", category: .common),
        .init(key: "public.json", chinese: "JSON 数据类型", english: "JSON data type", category: .common),
        .init(key: "public.plist", chinese: "属性列表数据类型", english: "Property list data type", category: .common),
        .init(key: "public.directory", chinese: "目录数据类型", english: "Directory data type", category: .common),
        .init(key: "public.folder", chinese: "文件夹数据类型", english: "Folder data type", category: .common),
        .init(key: "public.file", chinese: "普通文件数据类型", english: "Regular file data type", category: .common),
        .init(key: "public.image", chinese: "图片数据类型", english: "Image data type", category: .common),
        .init(key: "public.movie", chinese: "视频数据类型", english: "Movie data type", category: .common),
        .init(key: "public.audio", chinese: "音频数据类型", english: "Audio data type", category: .common),
        .init(key: "public.text", chinese: "文本数据类型", english: "Text data type", category: .common),
        .init(key: "public.log", chinese: "日志数据类型", english: "Log data type", category: .common),
        .init(key: "com.apple.package", chinese: "安装包数据类型", english: "Installer package data type", category: .common),
        .init(key: "com.apple.application-bundle", chinese: "应用包数据类型", english: "Application bundle data type", category: .common),
        .init(key: "com.apple.application", chinese: "可执行应用数据类型", english: "Executable application data type", category: .common),
        .init(key: "com.apple.dock-item", chinese: "Dock 项数据类型", english: "Dock item data type", category: .common),
        .init(key: "com.apple.traditional-mac-plain-file", chinese: "传统无扩展名文件类型", english: "Traditional extensionless file type", category: .common),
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
