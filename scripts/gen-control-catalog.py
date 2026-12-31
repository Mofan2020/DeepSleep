#!/usr/bin/env python3
"""从 Control*Handlers.swift 生成 DeepSleepMCP/ControlCatalog.swift。

MCP 工具清单必须和 ControlRouter 注册的方法一一对应（scripts/test-control-catalog.swift
会验证）。手写 288 个工具容易漏，改 handler 后重跑这个脚本即可：

    python3 scripts/gen-control-catalog.py
"""

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CORE = ROOT / "DeepSleep" / "Core"
OUT = ROOT / "DeepSleepMCP" / "ControlCatalog.swift"

VERBS = {
    "add": "添加", "remove": "移除", "update": "更新", "upsert": "添加或更新",
    "list": "列出", "set": "设置", "get": "读取", "toggle": "切换", "start": "启动",
    "stop": "停止", "refresh": "刷新", "status": "读取状态", "sync": "同步",
    "export": "导出", "import": "导入", "create": "创建", "delete": "删除",
    "install": "安装", "uninstall": "卸载", "restart": "重启", "run": "运行",
    "scan": "扫描", "clear": "清空", "cancel": "取消", "pause": "暂停",
    "resume": "恢复", "open": "打开", "close": "关闭", "write": "写入",
    "read": "读取", "restore": "恢复", "send": "发送", "probe": "探测",
    "publish": "发布", "evaluate": "评估", "apply": "应用", "reveal": "查看",
    "change": "修改", "terminate": "结束", "reset": "重置", "check": "检查",
    "ignore": "忽略", "force_quit": "强制退出", "discard": "丢弃", "trigger": "触发",
    "candidates": "列出候选", "settings": "设置", "add_all_trust": "全部加入信任",
    "authorize_all": "全部授权", "open_permission_settings": "打开系统设置",
    "refresh_permissions": "刷新权限状态", "check_folder_permissions": "检查文件夹权限",
    "refresh_certificates": "刷新证书列表", "run_renewal_check": "执行续期检查",
    "add_trust": "加入信任", "remove_trust": "移除信任", "ensure_tls": "配置 TLS 证书",
    "sync_hosts": "同步 Hosts", "file_list": "列出文件", "file_read": "读取文件",
    "file_write": "写入文件", "file_create": "新建文件", "file_create_directory": "新建文件夹",
    "file_rename": "重命名", "file_delete": "删除文件", "build_log": "读取构建日志",
    "read_log": "读取日志", "apply_repairs": "执行修复", "run_diagnostics": "运行诊断",
    "apply_zsh_block": "写入 zsh 配置", "refresh_shims": "重建命令软链接",
    "install_progress": "读取安装进度", "cancel_install": "取消安装",
    "update_config": "修改配置", "reset_config": "恢复默认配置", "php_modules": "读取 PHP 扩展",
    "port_occupants": "查看端口占用", "terminate_port_occupants": "结束占用端口的进程",
    "database_reveal_password": "查看数据库密码", "database_change_password": "修改数据库密码",
    "database_users": "列出数据库用户", "database_create_user": "创建数据库用户",
    "database_update_user_privileges": "修改数据库用户权限", "database_delete_user": "删除数据库用户",
    "adminer_install": "安装 Adminer", "adminer_start": "启动 Adminer", "adminer_stop": "停止 Adminer",
    "record_update": "修改部署记录", "record_remove": "移除部署记录",
    "app": "部署应用", "apps": "列出可部署应用", "records": "列出部署记录",
    "add_project": "添加 Hexo 项目", "create_project": "创建 Hexo 项目",
    "generate": "生成 Hexo 站点", "preview": "预览 Hexo 站点", "git_deploy": "Hexo 部署到 Git",
    "set_zone": "设置域名区域", "add_route": "添加隧道映射", "remove_route": "移除隧道映射",
    "apply_start": "应用并启动隧道", "install_cloudflared": "安装 cloudflared",
    "refresh_tunnels": "刷新隧道列表", "login": "登录授权", "web_start": "启动 WebUI",
    "web_stop": "停止 WebUI", "web_settings": "设置 WebUI", "publish_maintenance": "发布维护公告",
    "remove_maintenance": "移除维护公告", "set_enabled": "启用或停用", "set_move_to_trash": "设置移除方式",
    "clear_records": "清空记录", "request_permission": "请求相册权限", "add_folder": "添加文件夹",
    "remove_folder": "移除文件夹", "settings_get": "读取设置", "settings_set": "修改设置",
}

NOUNS = [
    ("alert_rule", "告警规则"), ("alert_rules", "告警规则"),
    ("app_restart_targets", "应用重启监控目标"), ("app_restart_target", "应用重启监控目标"),
    ("app_restart_candidates", "正在运行的应用"),
    ("audio", "音量"), ("automation_rules", "自动化规则"), ("automation_rule", "自动化规则"),
    ("automation", "自动化规则"), ("backup", "备份"),
    ("cancel_wake", "取消计划唤醒"), ("certificate_authority", "证书颁发机构"),
    ("certificates", "证书中心"), ("certificate", "证书"), ("chmod", "文件权限"),
    ("codesign_identities", "签名身份"), ("codesign", "代码签名"),
    ("countdown", "倒计时"), ("ddns", "DDNS"), ("deploy", "部署"),
    ("devtools", "开发者工具"), ("diagnostics", "系统诊断"), ("exernal_activity", "外部活动"),
    ("external_activity", "外部活动"), ("fan", "风扇"), ("hang_detection", "未响应检测"),
    ("hang", "未响应应用"), ("helper", "特权助手"), ("hermes_web", "Hermes Web"),
    ("hexo", "Hexo"), ("hold", "保持唤醒"), ("hosts", "Hosts"), ("keepalive", "AI 保活"),
    ("log", "运行日志"), ("lsof", "端口与进程"), ("monitor_config", "监控阈值"),
    ("monitor", "系统监控"), ("network", "网络工具"), ("nice", "进程优先级"),
    ("photo", "照片管理"), ("ping", "网络延迟"), ("plist", "Plist 编辑器"),
    ("power_settings", "电源设置"), ("preferences", "偏好设置"), ("quarantine", "隔离属性"),
    ("quick_quit", "快速退出"), ("release", "释放全部保持"), ("schedule_wake", "计划唤醒"),
    ("scheduled_command", "定时命令"), ("scheduling", "智能进程调度"),
    ("server_mode_config", "服务器模式设置"), ("server_mode", "服务器模式"),
    ("set_assertion", "保持唤醒"), ("set_sleep_disabled", "禁止睡眠"),
    ("shellconfig", "Shell 配置"), ("signature", "签名管理"), ("sleep_now", "立即睡眠"),
    ("status", "总览状态"), ("thermal", "温度"), ("trustme", "TrustMe 系统信任"),
    ("tunnel", "Cloudflare 内网穿透"), ("uninstall", "卸载"), ("update", "应用更新"),
    ("upscale", "图片超分"), ("uptime", "Mini Uptime"), ("wake_schedules", "计划唤醒"),
    ("weekly_restart", "每周重启"), ("wol", "网络唤醒"),
]

PARAM_DESCRIPTIONS = {
    "id": "资源 UUID", "name": "名称", "path": "文件或目录路径", "enabled": "是否启用",
    "port": "端口号", "content": "文本内容", "domain": "域名", "minutes": "分钟数",
    "target": "目标（域名 / 主机 / 进程等）", "command": "要执行的命令",
    "url": "地址", "host": "主机", "count": "数量", "type": "类型", "value": "取值",
    "key": "配置键", "account_id": "DDNS 账户 UUID", "zone": "域名区域（如 example.com）",
    "site_id": "站点 UUID", "interval_seconds": "间隔秒数", "timeout_seconds": "超时秒数",
    "quotes": "修剪后的问题", "symptom": "症状 id", "cron": "cron 表达式",
    "rule_id": "规则 UUID", "version": "版本号", "kind": "工具或资源类型",
    "method": "安装方式", "hostname": "主机名", "ip": "IP 地址", "label": "标签",
    "reason": "原因", "note": "备注", "subject": "主题 / 参数", "body": "正文",
    "title": "标题", "text": "文本", "lines": "行数", "state": "状态", "mode": "模式",
    "zone_id": "DDNS 区域 UUID", "primary": "主凭据", "secondary": "备用凭据（可选）",
    "from": "原路径", "to": "新路径", "password": "密码", "user": "用户名",
    "database": "数据库名", "ca_id": "证书颁发机构 UUID", "certificate_id": "证书 UUID",
    "site_id": "站点 UUID",
}

HELPER_PARAMS = {
    "controlUUID": [("id", "string", True, "资源 UUID")],
    "controlDevToolKind": [("kind", "string", True, "开发者工具类型，如 node / nginx / php")],
    "controlDevInstallMethod": [("method", "string", False, "安装方式：prebuilt / sourceBuild / pythonVenv")],
    "controlExpandedDirectory": [("path", "string", True, "目录路径")],
    "controlHexoRecord": [("id", "string", False, "Hexo 项目 UUID（或用 path）"), ("path", "string", False, "Hexo 项目目录路径")],
    "controlSiteBrowser": [("site_id", "string", True, "站点 UUID")],
    "controlMySQLPrivileges": [("privileges", "array", False, "MySQL 权限列表，默认 SELECT/INSERT/UPDATE/DELETE")],
    "controlBuildSite": [
        ("name", "string", False, "站点名称"), ("domain", "string", True, "站点域名"),
        ("document_root", "string", False, "站点文档根目录"),
        ("server_installation_id", "string", False, "Web 服务器的安装 UUID"),
        ("php_installation_id", "string", False, "PHP 的安装 UUID"),
        ("protocol_mode", "string", False, "http / https / both"),
        ("site_type", "string", False, "static / php / reverse-proxy / redirect"),
        ("http_port", "integer", False, "HTTP 端口"), ("https_port", "integer", False, "HTTPS 端口"),
        ("certificate_mode", "string", False, "automatic / custom"),
        ("certificate_ca_id", "string", False, "证书颁发机构 UUID"),
        ("certificate_id", "string", False, "证书 UUID"),
        ("upstream_url", "string", False, "反向代理上游地址"),
        ("redirect_target", "string", False, "重定向目标"), ("redirect_status", "integer", False, "重定向状态码"),
        ("rewrite_rule_file_id", "string", False, "重写规则文件 id"),
        ("manual_config", "boolean", False, "是否手写配置"),
        ("raw_config", "string", False, "手写完整配置"), ("extra_config", "string", False, "附加配置片段"),
    ],
    "controlParseTrigger": [("trigger", "object", True, "触发条件对象：type 为 time_window / power_source / app_running，其余字段按类型填")],
    "controlKeyAlgorithm": [("key_algorithm", "string", False, "密钥算法：rsa2048 / rsa3072 / rsa4096")],
    "controlTrustScope": [("trust_scope", "string", False, "信任范围：automatic / userOnly / systemOnly")],
    "controlSchedulingMatch": [("match", "string", True, "匹配方式：processName / executablePath / bundleIdentifier")],
    "controlDateParser": [],
}

PARAM_PATTERNS = [
    (re.compile(r'params\.reqString\("([a-zA-Z_0-9]+)"\)'), "string", True),
    (re.compile(r'params\.optString\("([a-zA-Z_0-9]+)"\)'), "string", False),
    (re.compile(r'params\.reqInt\("([a-zA-Z_0-9]+)"\)'), "integer", True),
    (re.compile(r'params\.optInt\("([a-zA-Z_0-9]+)"\)'), "integer", False),
    (re.compile(r'params\.reqDouble\("([a-zA-Z_0-9]+)"\)'), "number", True),
    (re.compile(r'params\.optDouble\("([a-zA-Z_0-9]+)"\)'), "number", False),
    (re.compile(r'params\.reqBool\("([a-zA-Z_0-9]+)"\)'), "boolean", True),
    (re.compile(r'params\.boolValue\("([a-zA-Z_0-9]+)"'), "boolean", False),
    (re.compile(r'params\.optStringArray\("([a-zA-Z_0-9]+)"\)'), "array", False),
    (re.compile(r'params\.optIntArray\("([a-zA-Z_0-9]+)"\)'), "array", False),
    (re.compile(r'params\.optObject\("([a-zA-Z_0-9]+)"\)'), "object", False),
]


def title_for(name: str) -> str:
    if name in VERBS and VERBS[name]:
        pass
    verb = ""
    rest = name
    # 最长前缀动词匹配（复合动词，如 certificate_create_authority 归到 certificate）
    for n in sorted(VERBS, key=len, reverse=True):
        if name == n:
            return VERBS[n]
        if name.startswith(n + "_"):
            verb = VERBS[n]
            rest = name[len(n) + 1:]
            break
    noun = ""
    for key, text in NOUNS:
        if rest == key or rest.startswith(key + "_"):
            noun = text
            extra = rest[len(key):].lstrip("_")
            if extra:
                extra_text = " ".join(VERBS.get(part, part) for part in extra.split("_"))
                noun = f"{noun}（{extra_text}）"
            break
    if not noun:
        noun = " ".join(VERBS.get(part, part) for part in rest.split("_")) if rest else ""
    if not verb:
        # 整个名字就是名词对象（例如 status / release）
        return title_for_simple(name, noun)
    return f"{verb}{noun}" if noun else VERBS[name.split("_")[0]]


def title_for_simple(name: str, noun: str) -> str:
    mapping = {
        "status": "读取总览状态", "release": "释放全部保持", "hold": "保持唤醒一段时间",
        "ping": "测试网络延迟", "uninstall": "卸载或准备卸载",
    }
    return mapping.get(name, noun or name)


def group_for(name: str) -> str:
    for key, text in NOUNS:
        if name.startswith(key):
            return text
    return "其他"


def parse_handlers():
    tools = []
    for path in sorted(CORE.glob("Control*Handlers.swift")):
        text = path.read_text(encoding="utf-8")
        pieces = re.split(r'\bregister\("', text)
        for piece in pieces[1:]:
            m = re.match(r'([a-z_0-9]+)"\)\s*\{\s*(?:params|_)\s+in', piece)
            if not m:
                continue
            name = m.group(1)
            close = piece.find("\n        }")
            body = piece[:close] if close >= 0 else piece
            params = {}
            order = []
            for pattern, typ, required in PARAM_PATTERNS:
                for pm in pattern.finditer(body):
                    pname = pm.group(1)
                    if pname not in params:
                        params[pname] = [typ, required]
                        order.append(pname)
                    else:
                        if required:
                            params[pname][1] = True
            for helper, plist in HELPER_PARAMS.items():
                if re.search(r'\b' + helper + r'\(', body):
                    for pname, typ, required, _desc in plist:
                        if pname not in params:
                            params[pname] = [typ, required]
                            order.append(pname)
            if 'controlUptimeConfig(from' in body or 'controlUptimeConfig(' in body:
                for pname, typ, required in [
                    ("name", "string", False), ("kind", "string", False), ("target", "string", False),
                    ("port", "integer", False), ("path", "string", False), ("address_family", "string", False),
                    ("interval_seconds", "integer", False), ("timeout_seconds", "integer", False),
                    ("retries", "integer", False), ("retry_delay_seconds", "integer", False),
                    ("failure_threshold", "integer", False), ("recovery_threshold", "integer", False),
                    ("is_enabled", "boolean", False), ("notify_on_down", "boolean", False),
                ]:
                    if pname not in params:
                        params[pname] = [typ, required]
                        order.append(pname)
            tools.append((name, params, order))
    return tools


def swift_string(text: str) -> str:
    return text.replace("\\", "\\\\").replace('"', '\\"')


def main():
    tools = parse_handlers()
    names = [t[0] for t in tools]
    dupes = {n for n in names if names.count(n) > 1}
    if dupes:
        print("duplicate tools:", dupes)
    lines = []
    lines.append("//")
    lines.append("//  ControlCatalog.swift")
    lines.append("//  deepsleep-mcp")
    lines.append("//")
    lines.append("//  由 scripts/gen-control-catalog.py 从 DeepSleep/Core/Control*Handlers.swift 生成。")
    lines.append("//  每个 ControlRouter 注册的方法对应一个 MCP 工具；改完 handler 重新跑脚本。")
    lines.append("//")
    lines.append("")
    lines.append("import Foundation")
    lines.append("")
    lines.append("struct ControlParam {")
    lines.append("    let name: String")
    lines.append("    let type: String")
    lines.append("    let description: String")
    lines.append("    let required: Bool")
    lines.append("    var enumValues: [String]? = nil")
    lines.append("    var itemsType: String? = nil")
    lines.append("    var defaultValue: JSONValue? = nil")
    lines.append("}")
    lines.append("")
    lines.append("struct ControlTool {")
    lines.append("    let name: String")
    lines.append("    let title: String")
    lines.append("    let description: String")
    lines.append("    let params: [ControlParam]")
    lines.append("}")
    lines.append("")
    lines.append("enum ControlCatalog {")
    lines.append("    static let tools: [ControlTool] = [")
    seen = set()
    for name, params, order in tools:
        if name in seen:
            continue
        seen.add(name)
        title = title_for(name)
        desc = f"{title}（{name}）。属于「{group_for(name)}」。参数含义见 inputSchema；返回 JSON 结果，失败时返回错误文本。"
        lines.append(f'        ControlTool(name: "{name}", title: "{swift_string(title)}",')
        lines.append(f'                    description: "{swift_string(desc)}",')
        lines.append("                    params: [")
        for pname in order:
            typ, required = params[pname]
            pdesc = PARAM_DESCRIPTIONS.get(pname, pname)
            req = "true" if required else "false"
            extra = ', itemsType: "string"' if typ == "array" else ""
            lines.append(f'                        ControlParam(name: "{pname}", type: "{typ}", description: "{swift_string(pdesc)}", required: {req}{extra}),')
        lines.append("                    ]),")
    lines.append("    ]")
    lines.append("")
    lines.append("    static func tool(named name: String) -> ControlTool? {")
    lines.append("        tools.first { $0.name == name }")
    lines.append("    }")
    lines.append("}")
    lines.append("")
    OUT.write_text("\n".join(lines), encoding="utf-8")
    print(f"wrote {OUT} ({len(seen)} tools)")


if __name__ == "__main__":
    sys.exit(main())
