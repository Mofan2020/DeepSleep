//
//  ChmodCalculator.swift
//  Deep Sleep
//
//  chmod 权限值的换算：八进制 ↔ 符号形式 ↔ 三组 rwx 开关。
//
//  为什么单独成文件、而且不 import SwiftUI：
//    这一层是纯算术，没有任何系统调用，界面怎么改它都不该跟着变。
//    scripts/test-chmod-calculator.swift 直接编译这份**真实源码**来测，
//    抄一份副本到脚本里迟早会漂移。
//
//  两条约定（跟 POSIX 对齐，不要自创）：
//    - 八进制一位 = 一组 rwx（r=4 w=2 x=1）。三位是组，四位时第一位
//      是三个特殊位的和：setuid=4、setgid=2、sticky=1。
//    - 符号形式里特殊位写在**对应组的执行位**上：setuid 写 owner 的 x 位，
//      setgid 写 group 的 x 位，sticky 写 other 的 x 位。执行位本身没有时
//      按老规矩用大写 S / T（小写 s/t 表示「特殊位 + 有执行权」）。
//
//  输入为什么这么严：
//    权限值写错一位就是「把文件权限改错了」，而且改完往往发现不了。
//    所以只认「chmod 自己认得的形状」：去掉前导零之后正好三位的（755）、
//    四位的（4755，第一位是特殊位 setuid=4 / setgid=2 / sticky=1），
//    以及全零（0 / 000，表示一位权限都没有）。空串、含非数字、出现 8/9、
//    位数对不上，一律返回 nil，让界面上能明确告诉用户「这个值填错了」，
//    而不是猜一个值去改别人的文件。
//
//    数字怎么解释完全按 chmod 的规矩来（这是本工具的立身之本）：
//    0755 与 755 是同一个值，4755 是「setuid + 755」，7777 是
//    「三个特殊位 + 777」。所以这里走的是数值拆位，不是字符串切位。
//

import Foundation

// MARK: - 权限值

/// 一组权限（owner / group / other 各一份）。
struct ChmodPermissions: Equatable {

    /// 三位 rwx。
    struct Triplet: Equatable {
        var read: Bool
        var write: Bool
        var execute: Bool

        init(read: Bool = false, write: Bool = false, execute: Bool = false) {
            self.read = read
            self.write = write
            self.execute = execute
        }

        /// 这一组折成的八进制数字（0...7）。
        var octalValue: Int {
            (read ? 4 : 0) | (write ? 2 : 0) | (execute ? 1 : 0)
        }

        /// 这一组的符号形式（三个字符）。
        var symbolic: String {
            String(read ? "r" : "-")
                + String(write ? "w" : "-")
                + String(execute ? "x" : "-")
        }
    }

    /// 所有者（user）。
    var owner: Triplet
    /// 同组用户（group）。
    var group: Triplet
    /// 其他人（other）。
    var other: Triplet

    /// setuid：程序运行时以文件属主身份执行。
    var setuid: Bool
    /// setgid：程序运行时以文件属组身份执行；目录上是「新建文件继承这个组」。
    var setgid: Bool
    /// sticky：目录里只有属主能删自己的文件（/tmp 就是这样）。
    var sticky: Bool

    init(
        owner: Triplet = Triplet(),
        group: Triplet = Triplet(),
        other: Triplet = Triplet(),
        setuid: Bool = false,
        setgid: Bool = false,
        sticky: Bool = false
    ) {
        self.owner = owner
        self.group = group
        self.other = other
        self.setuid = setuid
        self.setgid = setgid
        self.sticky = sticky
    }

    // MARK: - 输出

    /// 特殊位折成的那一位数字（0...7）。没有特殊位时是 0。
    var specialDigit: Int {
        (setuid ? 4 : 0) | (setgid ? 2 : 0) | (sticky ? 1 : 0)
    }

    /// 八进制形式：755 / 4755。
    ///
    /// 没有特殊位时是三位；有时是四位（第一位是特殊位之和）。
    var octalString: String {
        let groups = String(format: "%d%d%d",
                            owner.octalValue,
                            group.octalValue,
                            other.octalValue)
        let special = specialDigit
        return special == 0 ? groups : "\(special)\(groups)"
    }

    /// 符号形式：rwxr-xr-x。
    var symbolicString: String {
        var ownerPart = owner.symbolic
        var groupPart = group.symbolic
        var otherPart = other.symbolic

        if setuid {
            ownerPart = Self.replacingExecute(ownerPart, with: owner.execute ? "s" : "S")
        }
        if setgid {
            groupPart = Self.replacingExecute(groupPart, with: group.execute ? "s" : "S")
        }
        if sticky {
            otherPart = Self.replacingExecute(otherPart, with: other.execute ? "t" : "T")
        }

        return ownerPart + groupPart + otherPart
    }

    /// 可以直接交给 chmod 的数值形式（0o755 / 0o4755 这样的整数）。
    ///
    /// 特殊位在这里是 0o4000 / 0o2000 / 0o1000 —— 与 st_mode 里的
    /// S_ISUID / S_ISGID / S_ISVTX 是同一个位，不要跟「四位写法里第一位」
    /// 那个数字混起来。
    var modeValue: Int {
        (owner.octalValue << 6)
            | (group.octalValue << 3)
            | other.octalValue
            | (setuid ? 0o4000 : 0)
            | (setgid ? 0o2000 : 0)
            | (sticky ? 0o1000 : 0)
    }

    /// 把 triplet 的执行位换成特殊位字符。
    private static func replacingExecute(_ triplet: String, with character: Character) -> String {
        var characters = Array(triplet)
        characters[2] = character
        return String(characters)
    }

    // MARK: - 解析

    /// 解析八进制写法："755" / "0755" / "4755"。
    ///
    /// 合法形状跟 chmod 自己认得的一样：
    ///    - 三位：就是三组 rwx（"755"）；
    ///    - 四位：第一位是特殊位，后面三位是三组 rwx
    ///      （"4755" = setuid + 755，"6755" = setuid + setgid + 755）。
    ///      特殊位那一位是 4=setuid、2=setgid、1=sticky，可以相加。
    ///    - 全是零（"0" / "000"）：一位权限都没有。
    /// "0755" 与 "755" 是同一个值 —— 前导零只是补位，不改变含义。
    ///
    /// 非法返回 nil：空串、含非数字、出现 8 或 9、位数不是三/四位、
    /// 有效位数不足三位（"7" 这种没法确定是 007 还是 700 的写法）。
    ///
    /// 数字的解释走数值拆位（不是切字符串），所以 "0755" 与 "755"
    /// 必然得到同一个结果 —— 跟 chmod 的行为一致。
    static func fromOctal(_ text: String) -> ChmodPermissions? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // 只认十进制数字字符；8 和 9 在八进制里不存在。
        guard trimmed.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }

        // 前导零只是补位，去掉之后再判断形状（"0755"、"00755" 都等于 755）。
        let significant = String(trimmed.drop { $0 == "0" })
        guard significant.count <= 4 else { return nil }
        if significant.isEmpty {
            // 全零 —— 权限一位都没有（000）。
            return ChmodPermissions()
        }

        let value: Int
        switch significant.count {
        case 3:
            guard let groups = Int(significant, radix: 8) else { return nil }
            value = groups
        case 4:
            // 第一位是特殊位（1...7 = setgid/sticky/setuid 的和），
            // 后三位是三组 rwx。位序与 chmod 一致：d * 0o1000。
            guard let special = Int(significant.prefix(1)),
                  let groups = Int(significant.suffix(3), radix: 8),
                  (1...7).contains(special) else {
                return nil
            }
            value = special * 0o1000 + groups
        default:
            // 一位或两位的有效数字：形状不确定，拒绝。
            return nil
        }

        guard value >= 0, value <= 0o7777 else { return nil }
        // 位序与 chmod 一致：最高位 0o4000 是 setuid、0o2000 是 setgid、
        // 0o1000 是 sticky，低九位是三组 rwx。
        return fromMode(value)
    }

    /// 解析符号写法："rwxr-xr-x"（"-" 表示没有这一项权限）。
    ///
    /// 必须是九个字符。特殊位字符只能出现在它该在的位置：
    /// s/S 在 owner 的执行位，s/S 在 group 的执行位，t/T 在 other 的执行位。
    /// 位置不对（比如 t 出现在 owner 那一组）就是填错了，返回 nil。
    static func fromSymbolic(_ text: String) -> ChmodPermissions? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 9 else { return nil }
        let characters = Array(trimmed)

        // 普通位：只能是 r / w / x / -。
        let plainPositions = [0, 1, 3, 4, 6, 7]
        for index in plainPositions {
            let character = characters[index]
            guard character == "r" || character == "w" || character == "x" || character == "-" else {
                return nil
            }
        }
        // owner / group 的执行位可以多出 s / S（setuid / setgid）。
        for index in [2, 5] {
            let character = characters[index]
            guard character == "x" || character == "-" || character == "s" || character == "S" else {
                return nil
            }
        }
        // other 的执行位可以多出 t / T（sticky）。
        let otherExecute = characters[8]
        guard otherExecute == "x" || otherExecute == "-" || otherExecute == "t" || otherExecute == "T" else {
            return nil
        }

        let ownerExecute = characters[2]
        let groupExecute = characters[5]
        return ChmodPermissions(
            owner: Triplet(
                read: characters[0] == "r",
                write: characters[1] == "w",
                execute: ownerExecute == "x" || ownerExecute == "s"
            ),
            group: Triplet(
                read: characters[3] == "r",
                write: characters[4] == "w",
                execute: groupExecute == "x" || groupExecute == "s"
            ),
            other: Triplet(
                read: characters[6] == "r",
                write: characters[7] == "w",
                execute: otherExecute == "x" || otherExecute == "t"
            ),
            setuid: ownerExecute == "s" || ownerExecute == "S",
            setgid: groupExecute == "s" || groupExecute == "S",
            sticky: otherExecute == "t" || otherExecute == "T"
        )
    }

    /// 由 chmod 的数值形式（0o755 / 0o4755）反推各组权限。
    ///
    /// 用来显示「这个文件现在到底是什么权限」——读回来的是 st_mode 里的位，
    /// 不是从 `ls -l` 的输出里抠出来的。
    static func fromMode(_ mode: Int) -> ChmodPermissions {
        ChmodPermissions(
            owner: Triplet(
                read: mode & 0o400 != 0,
                write: mode & 0o200 != 0,
                execute: mode & 0o100 != 0
            ),
            group: Triplet(
                read: mode & 0o040 != 0,
                write: mode & 0o020 != 0,
                execute: mode & 0o010 != 0
            ),
            other: Triplet(
                read: mode & 0o004 != 0,
                write: mode & 0o002 != 0,
                execute: mode & 0o001 != 0
            ),
            setuid: mode & 0o4000 != 0,
            setgid: mode & 0o2000 != 0,
            sticky: mode & 0o1000 != 0
        )
    }

    // MARK: - 预设

    /// 常用权限值。名字是中文原文，界面上用 `L10n.t(preset.name)` 查表。
    static let presets: [(name: String, value: String)] = [
        ("755（目录常用）", "755"),
        ("644（文件常用）", "644"),
        ("700（仅本人可用）", "700"),
        ("600（仅本人可读写）", "600"),
        ("750（本人与同组可用）", "750"),
        ("640（本人可读写，同组只读）", "640"),
        ("664（同组可写）", "664"),
        ("777（所有人可读写执行）", "777"),
        ("444（所有人只读）", "444")
    ]
}
