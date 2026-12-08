//! Rust 侧的提示语翻译（SSH 交互提示、连接错误等会直接显示给用户）。
//! 与界面层同一套做法：源码写中文，英文时查表，{name} 为占位符。

use std::fmt::Display;
use std::sync::atomic::{AtomicBool, Ordering};

static ENGLISH: AtomicBool = AtomicBool::new(false);

/// code: zh / en（由界面层按设置解析后传入）
pub fn set_language(code: &str) {
    ENGLISH.store(code == "en", Ordering::Relaxed);
}

/// 带占位符的翻译：trf!("连接 {host} 失败", host = name)
#[macro_export]
macro_rules! trf {
    ($source:expr, $($name:ident = $value:expr),* $(,)?) => {
        $crate::i18n::trf_args($source, &[$((stringify!($name), &$value as &(dyn std::fmt::Display + Sync))),*])
    };
}

pub fn tr(source: &str) -> String {
    trf_args(source, &[])
}

pub fn trf_args(source: &str, args: &[(&str, &(dyn Display + Sync))]) -> String {
    let mut text = if ENGLISH.load(Ordering::Relaxed) {
        english(source).unwrap_or(source).to_string()
    } else {
        source.to_string()
    };
    for (name, value) in args {
        text = text.replace(&format!("{{{name}}}"), &value.to_string());
    }
    text
}

fn english(source: &str) -> Option<&'static str> {
    let translated = match source {
        "备用屏幕中的程序占用了终端，无法执行命令" => "An alternate-screen program occupies the terminal. Cannot execute a command.",
        "{capability} 当前不在可确认的 shell 提示符" => "{capability} is not at a verified shell prompt",

        "当前对话没有可用终端工具" => "This conversation has no available terminal tools",
        "AI 工具调用格式无效" => "Invalid AI tool call format",
        "AI 工具调用参数超过大小限制" => "AI tool arguments exceed the size limit",
        "AI 工具调用响应未完整结束" => "AI tool call response was incomplete",
        "一次只能请求一个终端命令" => "Only one terminal command can be requested at a time",
        "AI 工具调用参数格式无效" => "Invalid AI tool arguments",
        "AI 工具命令不能为空" => "AI tool command cannot be empty",
        "对话工具调用关联无效" => "Invalid tool call association in conversation",
        "对话消息格式无效" => "Invalid conversation message format",
        "对话工具调用缺少关联结果" => "A tool call is missing its result",
        "对话历史仅支持 user、assistant 和关联的 tool 消息" => "Conversation history supports only user, assistant, and associated tool messages",

        "命令不能为空" => "Command cannot be empty",
        "命令超过 4 KiB 限制" => "Command exceeds the 4 KiB limit",
        "命令包含不允许的控制字符" => "Command contains disallowed control characters",
        "调用 ID 不能为空" => "Call ID cannot be empty",
        "终端会话已结束" => "Terminal session has ended",
        "ZMODEM 传输期间不能执行命令" => "Cannot execute commands during a ZMODEM transfer",
        "ZMODEM 传输期间不能发送 AI 输入" => "Cannot send AI input during a ZMODEM transfer",
        "发送终端输入失败：{error}" => "Could not send terminal input: {error}",
        "当前 shell 命令行有未提交输入，请先清空或提交后重试" => "The shell has unsubmitted input. Clear or submit it before retrying.",
        "终端连接已关闭" => "Terminal connection is closed",
        "此终端不支持 AI 命令执行" => "This terminal does not support AI command execution",
        "该终端会话已有命令执行中" => "A command is already running in this terminal session",
        "当前不在可确认的 shell 提示符" => "The terminal is not at a verified shell prompt",
        "写入当前终端失败：{err}" => "Failed to write to the terminal: {err}",
        "执行调用 ID 已失效" => "Execution call ID is no longer valid",
        "目标终端已关闭，请重新发起请求" => "The target terminal was closed. Start a new request.",
        "所选目标终端已关闭或不存在，请重新选择" => "A selected terminal target was closed or no longer exists. Select targets again.",
        "所选目标终端当前无法执行命令（尚未就绪或不支持此操作），请等待就绪或重新选择" => "A selected terminal target cannot execute commands right now because it is not ready or does not support this operation. Wait until it is ready or select another target.",
        "目标终端列表无效" => "Invalid terminal target list",
        "请选择至少一个目标终端" => "Select at least one terminal target",
        "AI 工具必须指定目标终端" => "The AI tool must specify a terminal target",
        "AI 选择了未授权的目标终端" => "The AI selected a terminal that was not authorized",

        "无法启动 {command}：{err}" => "Failed to start {command}: {err}",
        "正在连接 {host}:{port} …" => "Connecting to {host}:{port} …",
        "连接 {host}:{port} 失败：{err}" => "Failed to connect to {host}:{port}: {err}",
        "连接 {host}:{port} 超时" => "Connection to {host}:{port} timed out",
        "无法打开串口 {port}：{err}" => "Failed to open serial port {port}: {err}",
        "进程已退出，退出码 {code}" => "Process exited with code {code}",
        "进程异常结束：{err}" => "Process ended abnormally: {err}",
        "配置文件格式错误：{err}" => "Config file is not valid JSON: {err}",
        "配置文件内容错误：{err}" => "Config file has invalid content: {err}",
        "配置文件由更新版本的 CTerminal 创建（配置版本 {version}），请升级后再打开" => "Config file was created by a newer CTerminal (config version {version}). Please upgrade to open it",
        "备份原配置文件失败：{err}" => "Failed to back up the original config file: {err}",
        "读取配置失败：{err}" => "Failed to read config: {err}",
        "创建配置目录失败：{err}" => "Failed to create config directory: {err}",
        "写入配置失败：{err}" => "Failed to write config: {err}",
        "串口已断开：{err}" => "Serial port disconnected: {err}",
        "无法解析主机名" => "Could not resolve host name",
        "连接已被远端关闭" => "Connection closed by the remote host",
        "连接中断：{err}" => "Connection lost: {err}",
        "无法访问系统钥匙串：{err}" => "Cannot access the system keychain: {err}",
        "保存到钥匙串失败：{err}" => "Failed to save to the keychain: {err}",
        "从钥匙串删除失败：{err}" => "Failed to delete from the keychain: {err}",
        "{action}失败：{err}" => "{action} failed: {err}",
        "启动 SFTP" => "Starting SFTP",
        "读取主目录" => "Reading home directory",
        "读取目录" => "Reading directory",
        "新建文件夹" => "Creating folder",
        "重命名" => "Renaming",
        "删除" => "Deleting",
        "打开远端文件" => "Opening remote file",
        "创建本地文件" => "Creating local file",
        "下载" => "Downloading",
        "写入本地文件" => "Writing local file",
        "保存文件" => "Saving file",
        "读取本地目录" => "Reading local directory",
        "打开本地文件" => "Opening local file",
        "创建远端文件" => "Creating remote file",
        "读取本地文件" => "Reading local file",
        "上传" => "Uploading",
        "SSH 尚未连接成功" => "SSH is not connected yet",
        "打开通道失败：{err}" => "Failed to open channel: {err}",
        "服务器不支持 {name}：{err}" => "The server does not support {name}: {err}",
        "连接已关闭" => "Connection closed",
        "无法确认主机 {host}:{port} 的真实性。" => "The authenticity of host {host}:{port} can't be established.",
        "{algorithm} 密钥指纹：{fingerprint}" => "{algorithm} key fingerprint is {fingerprint}",
        "是否信任并保存到 known_hosts？(yes/no/once) " => "Trust it and save to known_hosts? (yes/no/once) ",
        "写入 known_hosts 失败：{err}" => "Failed to write known_hosts: {err}",
        "警告：主机 {host}:{port} 的密钥已变更！" => "WARNING: the host key for {host}:{port} has changed!",
        "可能有人正在进行中间人攻击，也可能是服务器重装了系统。" => "Someone could be eavesdropping on you (man-in-the-middle), or the server was reinstalled.",
        "known_hosts 第 {line} 行记录的密钥与本次不同。" => "The key recorded on line {line} of known_hosts is different.",
        "新的 {algorithm} 密钥指纹：{fingerprint}" => "New {algorithm} key fingerprint: {fingerprint}",
        "仍然继续连接（本次）？(yes/no) " => "Continue connecting anyway (this time only)? (yes/no) ",
        "读取 known_hosts 失败：{err}" => "Failed to read known_hosts: {err}",
        "是否继续连接？(yes/no) " => "Continue connecting? (yes/no) ",
        "不是 SSH 配置" => "Not an SSH profile",
        "打开会话失败：{err}" => "Failed to open session: {err}",
        "申请终端失败：{err}" => "Failed to request a terminal: {err}",
        "启动 shell 失败：{err}" => "Failed to start shell: {err}",
        "连接已断开" => "Disconnected",
        "远端 shell 已退出，退出码 {code}" => "Remote shell exited with code {code}",
        "远端 shell 因信号终止" => "Remote shell terminated by a signal",
        "跳板机层级过深，可能存在循环引用" => "Too many jump hosts; there may be a loop",
        "找不到跳板机配置" => "Jump host profile not found",
        "跳板机必须是 SSH 配置" => "The jump host must be an SSH profile",
        "经由 {jump} 连接 {host}:{port} …" => "Connecting to {host}:{port} via {jump} …",
        "跳板机转发失败：{err}" => "Jump host forwarding failed: {err}",
        "经跳板机连接超时" => "Connection through the jump host timed out",
        "经跳板机连接失败：{err}" => "Connection through the jump host failed: {err}",
        "经由代理命令连接 {host}:{port} …" => "Connecting to {host}:{port} via proxy command …",
        "无法启动代理命令：{err}" => "Failed to start the proxy command: {err}",
        "经代理命令连接失败：{err}" => "Connection through the proxy command failed: {err}",
        "代理命令含不支持的占位符：%{token}" => "Unsupported token in the proxy command: %{token}",
        "{host} 的用户名：" => "Username for {host}: ",
        "已取消" => "Cancelled",
        "认证出错：{err}" => "Authentication error: {err}",
        "私钥不存在：{path}" => "Private key not found: {path}",
        "钥匙串中保存的密码已失效" => "The password saved in the keychain no longer works",
        "{user}@{host} 的密码：" => "{user}@{host}'s password: ",
        "密码错误" => "Wrong password",
        "认证失败：没有可用的认证方式通过" => "Authentication failed: no method succeeded",
        "无法读取私钥 {path}：{err}" => "Cannot read private key {path}: {err}",
        "私钥 {path} 的口令：" => "Passphrase for {path}: ",
        "口令错误" => "Wrong passphrase",
        "保存到系统钥匙串，下次自动使用？(y/N) " => "Save to the system keychain for next time? (y/N) ",
        "已保存" => "Saved",
        "远程转发 {bind}:{port} → {target}:{target_port}" => "Remote forward {bind}:{port} → {target}:{target_port}",
        "远程转发 {port} 失败：{err}" => "Remote forward {port} failed: {err}",
        "监听 {bind}:{port} 失败：{err}" => "Failed to listen on {bind}:{port}: {err}",
        "SOCKS 代理 {bind}:{port}" => "SOCKS proxy {bind}:{port}",
        "本地转发 {bind}:{port} → {target}:{target_port}" => "Local forward {bind}:{port} → {target}:{target_port}",
        "检查更新失败：{err}" => "Update check failed: {err}",
        "检查更新失败：返回内容无法识别" => "Update check failed: unrecognized response",
        "请先设置 AI API key" => "Set an AI API key first",
        "请先设置 AI 服务地址" => "Set the AI service URL first",
        "请先设置 AI 模型" => "Set an AI model first",
        "AI API key 格式无效" => "The AI API key format is invalid",
        "AI 请求失败，请检查网络和服务地址" => "AI request failed. Check the network and service URL",
        "AI 服务返回 HTTP {status}" => "AI service returned HTTP {status}",
        "读取 AI 响应失败" => "Failed to read the AI response",
        "AI 响应超过大小限制" => "The AI response exceeds the size limit",
        "AI 响应格式无法识别" => "The AI response format is not recognized",
        "AI 响应中没有 assistant 文本" => "The AI response has no assistant text",
        "对话消息数量必须为 1 到 {max}" => "The number of chat messages must be between 1 and {max}",
        "对话消息 role 仅支持 system、user、assistant" => "Chat message roles must be system, user, or assistant",
        "无法构造 AI 请求" => "Failed to construct the AI request",
        "AI 请求超过大小限制" => "The AI request exceeds the size limit",
        "AI 请求超过模型上下文限制，请缩短当前消息或减少附件" => "The request exceeds the model context limit. Shorten the current message or remove attachments.",
        "至少需要一个 AI 提示预设" => "At least one AI prompt preset is required",
        "AI 提示预设 ID 不能为空" => "AI prompt preset ID cannot be empty",
        "AI 提示预设名称不能为空" => "AI prompt preset name cannot be empty",
        "AI 提示预设内容不能为空" => "AI prompt preset content cannot be empty",
        "AI 提示预设 ID 重复：{id}" => "Duplicate AI prompt preset ID: {id}",
        "当前 AI 提示预设不存在，请重新选择" => "The active AI prompt preset does not exist. Please select it again",
        "所选 AI 提示预设不存在，请重新选择" => "The selected AI prompt preset does not exist. Please select it again",
        "AI 服务地址格式无效" => "The AI service URL is invalid",
        "AI 服务地址不能包含用户名、密码或查询参数" => "The AI service URL cannot contain user info or query parameters",
        "AI 服务地址必须使用 HTTP 或 HTTPS" => "The AI service URL must use HTTP or HTTPS",
        "AI 图片附件格式无效" => "Invalid AI image attachment format",
        "找不到 Cline SDK 运行环境" => "The Cline SDK runtime could not be found",
        "当前平台没有可下载的 Cline SDK 运行环境" => "The Cline SDK runtime is unavailable for this platform",
        "正在准备 Cline SDK…" => "Preparing the Cline SDK…",
        "正在下载 AI 运行环境…" => "Downloading the AI runtime…",
        "正在安装 Cline SDK…" => "Installing the Cline SDK…",
        "无法创建 Cline SDK 缓存目录" => "Could not create the Cline SDK cache directory",
        "无法解压 AI 运行环境" => "Could not extract the AI runtime",
        "无法安装 Cline SDK，请检查网络和磁盘空间" => "Could not install the Cline SDK. Check your network and disk space.",
        "无法启用 Cline SDK" => "Could not activate the Cline SDK",
        "下载 AI 运行环境失败，请检查网络" => "Could not download the AI runtime. Check your network.",
        "AI 运行环境文件校验失败" => "The AI runtime archive failed verification",
        "无法启动 Cline SDK" => "Could not start the Cline SDK",
        "Cline SDK 请求失败，请查看日志" => "The Cline SDK request failed. See the log for details.",
        "AI 请求已结束或不存在" => "The AI request has ended or does not exist",
        "AI 没有返回文字摘要" => "The AI returned no text summary",
        "AI 请求读取失败" => "Failed to read the AI stream",
        "AI 流式响应已截断" => "The AI stream ended before it was complete",
        "AI 流式响应格式无法识别" => "The AI stream format is not recognized",
        "AI 流式响应超过大小限制" => "The AI stream exceeds the size limit",
        "AI 回复因长度限制而截断" => "The AI reply was truncated by the output length limit",
        "AI 回复被内容安全策略拦截" => "The AI reply was blocked by a content safety policy",
        "AI 回复需要工具调用，但当前暂不支持" => "The AI reply requires a tool call, which is not supported yet",
        "AI 流式响应结束原因无法识别" => "The AI stream ended for an unrecognized reason",
        "对话历史仅支持 user 和 assistant 消息" => "Chat history supports only user and assistant messages",
        "等待 AI 响应头超时" => "Timed out waiting for AI response headers",
        "AI 请求已取消" => "The AI request was cancelled",
        "流式读取超时请输入正整数分钟" => {
            "Enter a positive whole number of minutes for the streaming read timeout"
        }
        "AI 流式响应读取超时" => "Timed out while reading the AI stream",
        "服务未返回 SSE 流式响应，请检查接口兼容性" => "The service did not return an SSE stream. Check API compatibility",
        "AI 服务在流中返回了错误" => "The AI service returned an error in the stream",
        "ZMODEM：对方在等待上传，请选择文件…" => "ZMODEM: the remote side is waiting for an upload, choose files…",
        "ZMODEM 已取消" => "ZMODEM cancelled",
        "ZMODEM 传输失败：{err}" => "ZMODEM transfer failed: {err}",
        "对方取消了传输" => "The remote side cancelled the transfer",
        "对方没有响应" => "The remote side stopped responding",
        "对方请求了不存在的文件数据" => "The remote side asked for data of a file that is not being sent",
        "收到了不属于任何文件的数据" => "Received data that belongs to no file",
        "文件在上传过程中被截短了" => "The file was truncated during the upload",
        "已上传" => "uploaded",
        "已保存到 {path}" => "saved to {path}",
        "{path} 超过 4GB，ZMODEM 不支持" => "{path} is larger than 4 GB, which ZMODEM does not support",
        "写入 {path} 失败：{err}" => "Failed to write {path}: {err}",
        "协议错误：{err}" => "Protocol error: {err}",
        "无法创建 {path}：{err}" => "Cannot create {path}: {err}",
        "无法创建目录 {path}：{err}" => "Cannot create directory {path}: {err}",
        "无法打开 {path}：{err}" => "Cannot open {path}: {err}",
        "读取文件失败：{err}" => "Failed to read file: {err}",
        _ => return None,
    };
    Some(translated)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn templates_and_fallback() {
        set_language("en");
        assert_eq!(
            crate::trf!("连接 {host}:{port} 超时", host = "example.com", port = 22),
            "Connection to example.com:22 timed out"
        );
        assert_eq!(
            crate::trf!("AI 服务返回 HTTP {status}", status = 503),
            "AI service returned HTTP 503"
        );
        assert_eq!(tr("请先设置 AI 模型"), "Set an AI model first");
        assert_eq!(tr("没有翻译的句子"), "没有翻译的句子");
        set_language("zh");
        assert_eq!(
            crate::trf!("连接 {host}:{port} 超时", host = "example.com", port = 22),
            "连接 example.com:22 超时"
        );
        assert_eq!(
            crate::trf!("AI 服务返回 HTTP {status}", status = 503),
            "AI 服务返回 HTTP 503"
        );
    }
}
